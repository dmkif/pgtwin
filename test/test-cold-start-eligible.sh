#!/bin/bash
# Unit test for no_primary_in_cluster(): the check that lets a standby stay eligible for promotion
# when no primary exists anywhere (no PostgreSQL and no Pacemaker needed).
# Usage: bash test/test-cold-start-eligible.sh
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT="$HERE/../pgtwin"
extract() { awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" { p=1 } p { print } p && /^}/ { p=0 }' "$AGENT"; }
code=$(extract no_primary_in_cluster); [ -n "$code" ] || { echo "FAIL: no_primary_in_cluster not found in agent"; exit 1; }
eval "$code"
code=$(extract no_promoted_instance_in_cib); [ -n "$code" ] || { echo "FAIL: no_promoted_instance_in_cib not found in agent"; exit 1; }
eval "$code"

STORE=$(mktemp -d); trap 'rm -rf "$STORE"' EXIT
OCF_RESKEY_pgport=5432
PSQL="$STORE/fake-psql"; printf '#!/bin/sh\necho "$FAKE_IN_RECOVERY"\n' > "$PSQL"; chmod +x "$PSQL"
run_as_pguser() { "$@"; }
resolve_cluster_node_to_hostname() { echo "$1"; }
pgtwin_peer_member() { [ -n "$FAKE_PEER" ] && echo "$FAKE_PEER"; }
pgtwin_peer() { echo pg-b; }
# fencing and the cluster's record of the non-member peer: FAKE_FENCING=yes|no, FAKE_CLEAN=yes|no
fencing_enabled() { [ "$FAKE_FENCING" = yes ]; }
peer_offline_clean() { [ "$1" = pg-b ] && [ "$FAKE_CLEAN" = yes ]; }
OCF_RESOURCE_INSTANCE="postgres-db:0"
# crm_resource -W stub: FAKE_CIB=promoted|nopromoted|fail (default: fail)
crm_resource() {
    case "$FAKE_CIB" in
        promoted)   printf 'resource postgres-db is running on: pg-a Promoted\nresource postgres-db is running on: pg-b\n' ;;
        nopromoted) printf 'resource postgres-db is running on: pg-b\n' ;;
        *)          return 1 ;;
    esac
}

fail=0
export FAKE_IN_RECOVERY FAKE_PEER FAKE_CIB FAKE_FENCING FAKE_CLEAN
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; fail=$((fail + 1)); fi; }

FAKE_PEER=pg-b; FAKE_IN_RECOVERY=t; no_primary_in_cluster; check "peer is a standby too -> no primary" 0 $?
FAKE_PEER=pg-b; FAKE_IN_RECOVERY=f; no_primary_in_cluster; check "peer is the primary -> veto stays"   1 $?
FAKE_PEER=pg-b; FAKE_IN_RECOVERY=;  no_primary_in_cluster; check "peer does not answer -> veto stays"  1 $?
FAKE_PEER=;     FAKE_IN_RECOVERY=t; FAKE_CIB=nopromoted; FAKE_FENCING=no;  FAKE_CLEAN=yes; no_primary_in_cluster; check "no peer member, no fencing -> veto stays"            1 $?
FAKE_PEER=;     FAKE_IN_RECOVERY=t; FAKE_CIB=nopromoted; FAKE_FENCING=yes; FAKE_CLEAN=no;  no_primary_in_cluster; check "no peer member, not offline and clean -> veto stays" 1 $?
FAKE_PEER=;     FAKE_IN_RECOVERY=t; FAKE_CIB=promoted;   FAKE_FENCING=yes; FAKE_CLEAN=yes; no_primary_in_cluster; check "peer fenced, CIB shows a primary -> veto stays"     1 $?
FAKE_PEER=;     FAKE_IN_RECOVERY=t; FAKE_CIB=fail;       FAKE_FENCING=yes; FAKE_CLEAN=yes; no_primary_in_cluster; check "peer fenced, CIB unreadable -> veto stays"          1 $?
FAKE_PEER=;     FAKE_IN_RECOVERY=t; FAKE_CIB=nopromoted; FAKE_FENCING=yes; FAKE_CLEAN=yes; no_primary_in_cluster; check "peer fenced, CIB shows no primary -> eligible"      0 $?
FAKE_FENCING=; FAKE_CLEAN=
FAKE_PEER=pg-b; FAKE_IN_RECOVERY=;  FAKE_CIB=promoted;   no_primary_in_cluster; check "peer silent, CIB shows a primary -> veto stays"   1 $?
FAKE_PEER=pg-b; FAKE_IN_RECOVERY=;  FAKE_CIB=nopromoted; no_primary_in_cluster; check "peer silent, CIB shows no primary -> eligible"    0 $?
FAKE_PEER=pg-b; FAKE_IN_RECOVERY=;  FAKE_CIB=fail;       no_primary_in_cluster; check "peer silent, CIB unreadable -> veto stays"        1 $?
FAKE_PEER=pg-b; FAKE_IN_RECOVERY=f; FAKE_CIB=nopromoted; no_primary_in_cluster; check "peer answers as primary -> veto stays (CIB ignored)" 1 $?

[ $fail -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit $fail
