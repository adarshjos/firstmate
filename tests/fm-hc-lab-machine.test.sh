#!/usr/bin/env bash
# Lab machine support regressions with a fake hc. Oracle: a machine is added
# only to a lab-owned core with an fm-hclab- remote session, remote cleanup
# stops only that session, and a changed VM default-session list fails the
# tripwire. No real hc, machine, or network call is made.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
# shellcheck source=tests/hc-test-safety.sh
. "$ROOT/tests/hc-test-safety.sh"
TMP_ROOT=$(fm_test_tmproot fm-hc-lab-machine-tests)
LAB=$ROOT/bin/fm-hc-lab.sh
export FM_HC_LAB_DIR="$TMP_ROOT/lab" FM_HC_LAB_SOCK_DIR="$TMP_ROOT/sockets"
export XDG_STATE_HOME="$TMP_ROOT/state" XDG_RUNTIME_DIR="$TMP_ROOT/runtime"
export FAKE_LOG="$TMP_ROOT/hc.log" FAKE_VM_LIST="$TMP_ROOT/vm-list.json"
mkdir -p "$TMP_ROOT/fakebin" "$XDG_STATE_HOME/herdr-core"
printf 'real state\n' > "$XDG_STATE_HOME/herdr-core/state"
: > "$FAKE_LOG"
printf '{"terminals":[{"id":"t3","activity":"1"}]}\n' > "$FAKE_VM_LIST"
cat > "$TMP_ROOT/fakebin/hc" <<'SH'
#!/usr/bin/env bash
printf 'HC_SESSION=%s %s\n' "${HC_SESSION:-}" "$*" >> "$FAKE_LOG"
case "$*" in
  "server status --json") printf '{"pid":123}\n' ;;
  exec*"hc ls --json") [ "${FAKE_LS_FAIL:-}" = 1 ] && exit 1; cat "$FAKE_VM_LIST" ;;
  machine\ add*) [ "${FAKE_ADD_FAIL:-}" = 1 ] && exit 1; : ;;
  machine\ rm*) [ "${FAKE_RM_FAIL:-}" = 1 ] && exit 1; : ;;
esac
exit 0
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_ROOT/fakebin/ps"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_ROOT/fakebin/sleep"
chmod +x "$TMP_ROOT/fakebin/"*
export FM_HC_BIN="$TMP_ROOT/fakebin/hc" PATH="$TMP_ROOT/fakebin:$PATH"

refuse() {
  local diagnostic=$1
  shift
  if "$@" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"; then
    fail "unexpected success: $*"
  fi
  grep -q "$diagnostic" "$TMP_ROOT/err" || fail "missing diagnostic '$diagnostic' in: $(cat "$TMP_ROOT/err")"
}

S=fm-hclab-mach
bash "$LAB" provision "$S" 2>/dev/null

# machine-add refusals: nothing may reach `machine add`.
: > "$FAKE_LOG"
refuse "refusing session name 'default'" bash "$LAB" machine-add "$S" vm default 'ssh x'
refuse "must start with 'fm-hclab-'" bash "$LAB" machine-add "$S" vm fm-worker 'ssh x'
refuse "refusing an empty session name" bash "$LAB" machine-add "$S" vm '' 'ssh x'
refuse 'machine name' bash "$LAB" machine-add "$S" 'Bad Name' fm-hclab-r 'ssh x'
refuse 'requires a --via' bash "$LAB" machine-add "$S" vm fm-hclab-r ''
refuse 'missing fleet-state tripwire' bash "$LAB" machine-add fm-hclab-unowned vm fm-hclab-r 'ssh x'
refuse "refusing session name 'default'" bash "$LAB" machine-add default vm fm-hclab-r 'ssh x'
refuse 'run forbids machine' bash "$LAB" run "$S" machine add --name vm
! grep -q 'machine add' "$FAKE_LOG" || fail "a refused machine-add reached hc: $(cat "$FAKE_LOG")"

# The test safety guard refuses the same cases before the helper runs.
refuse 'not an fm-hclab- lab session' hc_test_refuse_if_unsafe_machine "$S" default
refuse 'empty remote session' hc_test_refuse_if_unsafe_machine "$S" ''
refuse 'not an fm-hclab- lab session' hc_test_refuse_if_unsafe_machine default fm-hclab-r
hc_test_refuse_if_unsafe_machine "$S" fm-hclab-r || fail 'guard refused a valid lab pair'

# A failed add or an unreadable VM list leaves no machine record.
refuse 'could not add machine' env FAKE_ADD_FAIL=1 bash "$LAB" machine-add "$S" vm fm-hclab-r 'ssh x'
refuse 'removing machine' env FAKE_LS_FAIL=1 bash "$LAB" machine-add "$S" vm fm-hclab-r 'ssh x'
[ ! -e "$FM_HC_LAB_DIR/$S/machines/vm.session" ] || fail 'failed add left a machine record'
grep -q 'HC_SESSION=fm-hclab-mach machine rm vm' "$FAKE_LOG" || fail 'failed add did not remove the machine entry'

# Valid add: lab core only, remote lab session, VM list recorded.
: > "$FAKE_LOG"
hc_test_safe_machine_add "$ROOT" "$S" vm fm-hclab-r 'ssh -o BatchMode=yes agent@host' 2>/dev/null
grep -q "^HC_SESSION=$S machine add --name vm --session fm-hclab-r --via ssh -o BatchMode=yes agent@host\$" "$FAKE_LOG" \
  || fail "machine add was not pinned to the lab core: $(cat "$FAKE_LOG")"
[ "$(cat "$FM_HC_LAB_DIR/$S/machines/vm.vm-default.txt")" = '["t3"]' ] \
  || fail 'VM default list not recorded as addresses'
refuse 'already recorded' bash "$LAB" machine-add "$S" vm fm-hclab-r 'ssh x'

# Tripwire: activity noise passes, a changed address list fails.
printf '{"terminals":[{"id":"t3","activity":"2"}]}\n' > "$FAKE_VM_LIST"
bash "$LAB" machine-check "$S" vm || fail 'activity-only change failed the tripwire'
printf '{"terminals":[{"id":"t3"},{"id":"t9"}]}\n' > "$FAKE_VM_LIST"
refuse 'MACHINE TRIPWIRE FAILED' bash "$LAB" machine-check "$S" vm
printf '{"terminals":[]}\n' > "$FAKE_VM_LIST"
refuse 'MACHINE TRIPWIRE FAILED' bash "$LAB" machine-check "$S" vm
refuse 'refusing unverified check' env FAKE_LS_FAIL=1 bash "$LAB" machine-check "$S" vm

# Teardown refuses while the VM list is changed, keeping the lab for inspection.
refuse 'MACHINE TRIPWIRE FAILED' bash "$LAB" teardown "$S"
[ -d "$FM_HC_LAB_DIR/$S" ] || fail 'failed machine tripwire removed the lab'

# A failed machine rm keeps the records so removal can be retried.
printf '{"terminals":[{"id":"t3"}]}\n' > "$FAKE_VM_LIST"
refuse 'keeping records for retry' env FAKE_RM_FAIL=1 bash "$LAB" teardown "$S"
[ -f "$FM_HC_LAB_DIR/$S/machines/vm.session" ] || fail 'failed machine rm dropped the record'

# Restored list: teardown stops only the recorded lab session on the machine.
printf '{"terminals":[{"id":"t3"}]}\n' > "$FAKE_VM_LIST"
: > "$FAKE_LOG"
bash "$LAB" teardown "$S" 2>/dev/null
grep -q "^HC_SESSION=$S exec --on vm --timeout 60 --env HC_SESSION=fm-hclab-r -- hc server stop --json\$" "$FAKE_LOG" \
  || fail "remote stop missing or not limited to the lab session: $(cat "$FAKE_LOG")"
! grep -E 'server stop' "$FAKE_LOG" | grep -q 'HC_SESSION=default' || fail 'remote stop targeted default'
grep -q "HC_SESSION=$S machine rm vm" "$FAKE_LOG" || fail 'machine entry not removed'
[ ! -e "$FM_HC_LAB_DIR/$S" ] || fail 'teardown retained session'
printf 'ok - lab machine add is guarded, cleanup is lab-only, VM tripwire fails on change\n'
