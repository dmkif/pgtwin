# Generation register: fencing without SBD

## Why

A two-node pgtwin pair needs a way to decide who may write when the nodes cannot see each other.
Disk-based SBD does this, but needs a shared disk (iSCSI LUN). Without one, the remaining options
were a power device (`fence_pve`) plus `fence_pgtwin`. In the lab this lost data: in a full
partition (case E below) 213 of 894 acknowledged rows were missing afterwards, because a node that
only *believes* its peer is dead promotes and acknowledges commits alone while the old primary
still acknowledges commits too.

The register replaces that guess with a record both nodes must change before they act alone.

## How it works

One record, `gen=<n> holder=<node> mode=sync|alone`, stored where both nodes can reach it and
changed only by compare-and-set:

| Action | Who | Rule |
|---|---|---|
| `promote` | node that wants to become primary | refused if the peer holds the record with `mode=alone`; otherwise `gen+1`, `holder=self`, `mode=sync` |
| `relax` | primary, before it acknowledges commits without the standby | only the holder of the current `gen` |
| `resync` | primary, when the standby is synchronous again | only the holder of the current `gen` |
| `lost` | any node | true if the peer holds the record while the local PostgreSQL still runs as primary |

So at most one node can ever be in `mode=alone`, and a node that was primary but lost the record
knows it at once.

The agent asks the register before every promote and before every "acknowledge alone"
(`mark_peer_unsynced`). With the peer gone it relaxes right after the promotion and lets the VIP
start; the CIB bookkeeping follows in the background (otherwise the CIB writes abort the
transition before the VIP starts, which cost several seconds).

`fence_pgtwin_register` is the only fence device per node. On a fence request it:

1. reads the record; not readable: refuses (no takeover, no writing alone);
2. if this node is a primary that lost the record: resets its PostgreSQL client connections
   (`ss -K`, their commits hang in the sync wait otherwise) and restarts this node;
3. if this node holds the record: `relax`; otherwise `promote`;
4. power-cycles the peer in the background, if `/etc/pgtwin-register.power` exists (optional,
   root only, contains credentials). The register gives the safety, the power cycle only the speed.

`pgtwin-thaw-guard` (FIFO 80) restarts a node that stood still (VM paused, host stall) for
corosync token + consensus or longer. After a standstill of one token time it asks the register
for 8 s and restarts the node if the peer won. Without it a thawed node may rejoin with its old
view for a few milliseconds, which was enough for Pacemaker to stop the healthy primary.

`pgtwin-link-check` restarts a node once if a managed ethernet interface has no carrier 90 s after
the boot (at most once per 30 minutes). Seen once in seven self-fence restarts in the lab: a
virtio NIC came up without carrier, the node joined over the other ring, was never promotable but
stayed out as a standby until someone reset it.

## Backend

`pgtwin-register` ships with one backend, `pve`: the comment of a cluster-wide Proxmox directory
mapping (pmxcfs), written through the API with the digest as compare-and-set. Any Proxmox node of
the cluster can serve it; a Proxmox node without quorum cannot write it. Config in
`/etc/pgtwin-register.conf` (see the header of `pgtwin-register`), an API token with the right to
change that one mapping.

Other backends only need the same compare-and-set on one small record (etcd, Consul, a third
PostgreSQL, a cloud object with conditional writes). The register must live outside both nodes.

## Setup (Pacemaker)

```
primitive fence-reg-a stonith:fence_pgtwin_register params pcmk_host_list=<node-a> \
    op monitor interval=60s timeout=30s meta failure-timeout=60s
primitive fence-reg-b stonith:fence_pgtwin_register params pcmk_host_list=<node-b> \
    op monitor interval=60s timeout=30s meta failure-timeout=60s
location l-fence-reg-a fence-reg-a -inf: <node-a>
location l-fence-reg-b fence-reg-b -inf: <node-b>
property priority-fencing-delay=1s
```

No `fencing_topology`. Then on both nodes:

```
systemctl enable --now pgtwin-thaw-guard pgtwin-link-check
```

Lab timing: corosync `token: 1000`, `consensus: 1200`, 2 vCPU per node. A primary that stands
still for 2 s or more then fails over; 1.5 s does not.

## Results (lab, 2026-12-18/19)

Two VMs (PostgreSQL 18, Pacemaker 3.0, `rep_mode=sync`), a writer with one pooled connection
through the VIP; the Proxmox API was blocked in most cases, so no power cycle could help. "Gap" is
the longest time between two acknowledged inserts. Acknowledged rows lost: 0 in every case, and
never two writable nodes.

| Case | What happens | Gap |
|---|---|---|
| E | full partition 240 s, Proxmox API back after 120 s | 5.6 s |
| E0 | full partition, API blocked the whole time | 5.0 s |
| A | partition, API blocked only for the standby | 5.6 s |
| E, standby wins | the old primary self-fences (fence delay forced) | 7.8 - 9.5 s (8 runs) |
| HOST | the primary's VM is killed, API blocked | 7.8 s |
| T2 | standby frozen 300 s | 4.8 s |
| C10b | primary frozen 480 s, resumed into a partition | 7.7 s |
| HOSTALONE | standby killed, then the primary; only the stale standby returns | stays read-only until the old primary is back (by design) |
| NOREG | partition and register unreachable for both | commits wait (264 s, by design) |
| vzdump | snapshot backup of the primary (guest fs-freeze) | 0.7 - 1.4 s, no failover |
| link check | NIC without carrier at boot (link down on the host) | one restart, no loop; carrier back on the next boot |

The same case E with `fence_pve` + `fence_pgtwin`: 213 of 894 acknowledged rows lost.

## Limits

- Register and peer both unreachable: commits wait until one of them is back. That is the price
  of not guessing.
- `force_promotion=true` bypasses the register, as it bypasses the other checks.
- The register needs a place outside both nodes. Proxmox provides one; plain KVM needs another
  backend.
