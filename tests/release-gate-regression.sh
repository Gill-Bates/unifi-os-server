#!/usr/bin/env bash
#
# tests/release-gate-regression.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Regression suite for docker/healthcheck.sh and docker/lib/release-gate.sh against mock tools.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HC="$REPO/docker/healthcheck.sh"
BASH_BIN="$(command -v bash)"
BUILD_SH="$REPO/docker/build.sh"
EXTRACTOR="$REPO/docker/extract-uosserver.sh"
WORK=""
cleanup() { local rc=$?; [ -n "$WORK" ] && rm -rf -- "${WORK:?}"; return "$rc"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
WORK="$(mktemp -d "${TMPDIR:-/tmp}/release-gate-regression.XXXXXX")" || exit 1
N_PASS=0; N_FAIL=0
OUT="$WORK/out"; RC=0
MOCK="$WORK/mock"; mkdir -p "$MOCK"

chk() {  # chk <description> <command...>
    local desc="$1"; shift
    if "$@"; then N_PASS=$((N_PASS+1)); else N_FAIL=$((N_FAIL+1)); printf 'FAIL   %s\n' "$desc"; fi
}
extract_function() { sed -n "/^$2() {\$/,/^}\$/p" "$1"; }

eval "$(extract_function "$EXTRACTOR" check_output_is_fresh)"
OUTPUT_FIX="$WORK/extractor-output"; mkdir -p "$OUTPUT_FIX"
output_is_stale() { ! check_output_is_fresh "$1"; }
chk "extractor preflight accepts an empty output directory" check_output_is_fresh "$OUTPUT_FIX"
printf 'previous archive\n' > "$OUTPUT_FIX/uosserver.tar"
chk "extractor preflight refuses a previous archive" output_is_stale "$OUTPUT_FIX"
chk "extractor preflight leaves a previous archive unchanged" grep -Fxq 'previous archive' "$OUTPUT_FIX/uosserver.tar"
rm -f "$OUTPUT_FIX/uosserver.tar"
printf 'previous completion target\n' > "$WORK/extractor-completion-target"
ln -s "$WORK/extractor-completion-target" "$OUTPUT_FIX/.extraction-done"
chk "extractor preflight refuses a completion symlink" output_is_stale "$OUTPUT_FIX"
chk "extractor preflight preserves completion symlink and target" test -L "$OUTPUT_FIX/.extraction-done" -a "$(cat "$WORK/extractor-completion-target")" = 'previous completion target'
rm -f "$OUTPUT_FIX/.extraction-done"
ln -s "$WORK/missing-completion-target" "$OUTPUT_FIX/uosserver.tar"
chk "extractor preflight refuses a dangling artifact symlink" output_is_stale "$OUTPUT_FIX"
chk "extractor preflight preserves a dangling symlink" test -L "$OUTPUT_FIX/uosserver.tar"
rm -f "$OUTPUT_FIX/uosserver.tar"

eval "$(extract_function "$EXTRACTOR" stop_installer)"
sleep 30 &
TEST_INSTALLER_PID=$!
sleep 30 &
TEST_SIBLING_PID=$!
INSTALLER_PID="$TEST_INSTALLER_PID"
stop_installer
chk "extractor stop clears only its owned pid" test -z "$INSTALLER_PID"
# A zombie still answers kill -0, so a gone pid proves the child was reaped; wait's status for a
# reaped pid differs between bash versions (127 on 5.3, the saved status on 5.2).
chk "extractor stop reaps its child" bash -c '! kill -0 "$1" 2>/dev/null' _ "$TEST_INSTALLER_PID"
chk "extractor stop leaves unrelated child alive" kill -0 "$TEST_SIBLING_PID"
kill -TERM "$TEST_SIBLING_PID" 2>/dev/null || true
wait "$TEST_SIBLING_PID" 2>/dev/null || true
has() { grep -qF -- "$1" "$OUT"; }
rc_is() { [ "$RC" -eq "$1" ]; }

# Mocks read their behaviour from files under $WORK/state.
STATE="$WORK/state"
mkdir -p "$STATE"
cat >"$MOCK/systemctl" <<'MOCK'
#!/usr/bin/env bash
S="$MOCK_STATE"
[ -e "$S/systemctl-hang" ] && exec sleep 30
case "$1" in
    is-system-running) cat "$S/system-state" 2>/dev/null; [ "$(cat "$S/system-state")" = running ] ;;
    --failed) cat "$S/failed" 2>/dev/null ;;
    list-units) [ -e "$S/list-fail" ] && exit 1; cat "$S/units" 2>/dev/null ;;
    show) cat "$S/show" 2>/dev/null ;;
esac
MOCK
cat >"$MOCK/ss" <<'MOCK'
#!/usr/bin/env bash
[ -e "$MOCK_STATE/ss-fail" ] && exit 1
cat "$MOCK_STATE/ss" 2>/dev/null
MOCK
chmod +x "$MOCK"/*

set_state() {  # set_state <system-state> <show-block-file-content>; defaults: both listeners up
    rm -f "$STATE"/*
    printf '%s\n' "$1" >"$STATE/system-state"
    printf 'unifi.service loaded active running unifi\nnginx.service loaded active running nginx\n' >"$STATE/units"
    printf '%s\n' "$2" >"$STATE/show"
    printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\nLISTEN 0 128 *:8080 *:* users:(("java",pid=1601,fd=9))\n' >"$STATE/ss"
}
notify_block() {  # notify_block <id> <type> <status> [main-pid]
    printf 'Id=%s\nType=%s\nActiveState=active\nSubState=running\nMainPID=%s\nStatusText=%s\n\n' "$1" "$2" "${4:-1601}" "$3"
}
# Shape taken from the unconfigured Network application in CI run 48290713028.
GOOD_STATUS='{"version":"10.6.109","isConfigured":false,"info":{"startedAt":1,"isReadyForSetup":true},"controllerStatus":"READY","abridged":true}'
OLD_STATUS='{"version":"10.6.109","isConfigured":false,"info":{"startedAt":1}}'
run_hc() {
    env -i PATH="$MOCK:/usr/bin:/bin" MOCK_STATE="$STATE" HEALTHCHECK_CMD_TIMEOUT="${HC_TIMEOUT:-5}" \
        HEALTHCHECK_PROC_ROOT="$WORK/proc" \
        "$BASH_BIN" "$HC" "$@" >"$OUT" 2>&1
    RC=$?
}
plain_block() { printf 'Id=nginx.service\nType=forking\nActiveState=active\nSubState=running\nMainPID=900\nStatusText=\n\n'; }

# --- healthcheck.sh ----------------------------------------------------------
set_state running "$(notify_block unifi.service notify "$GOOD_STATUS"; plain_block)"; run_hc
chk "healthy: exit 0" rc_is 0
chk "healthy: RESULT PASS" has "RESULT PASS"
chk "healthy: network-ready OK" has "CHECK network-ready OK"

set_state running "$(notify_block renamed-network-app.service notify "$GOOD_STATUS")"; run_hc
chk "renamed unit still OK (found by content, not name)" has "CHECK network-ready OK"
chk "unconfigured controller (isConfigured false) is ready" has "controllerStatus READY"

set_state running "$(notify_block unifi.service notify "$OLD_STATUS")"; run_hc
chk "notify JSON without controllerStatus is not ready proof: UNKNOWN" has "CHECK network-ready UNKNOWN"
chk "notify JSON without controllerStatus: exit 2" rc_is 2

set_state running "$(notify_block unifi.service notify "${GOOD_STATUS/READY/STARTING}")"; run_hc
chk "controllerStatus STARTING: network-ready FAIL" has "CHECK network-ready FAIL"

set_state running "$(notify_block other.service notify "$GOOD_STATUS" 4242)"; run_hc
chk "notify unit whose MainPID does not own the inform port: UNKNOWN" has "CHECK network-ready UNKNOWN"
chk "foreign notify unit: origin not proven in detail" has "origin not proven"

set_state running "$(notify_block other.service notify "$GOOD_STATUS" 4242; notify_block unifi.service notify "$GOOD_STATUS")"; run_hc
chk "a foreign notify unit does not hide the owning unit" has "CHECK network-ready OK"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"
printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\nLISTEN 0 128 *:8080 *:*\n' >"$STATE/ss"; run_hc
chk "listener without owner information: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"
printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\nLISTEN 0 128 *:18080 *:* users:(("java",pid=1601,fd=9))\n' >"$STATE/ss"; run_hc
chk "inform port match is exact for the owner lookup: UNKNOWN" has "CHECK network-ready UNKNOWN"

# Owner proof by socket uid when ss hides the owner pid (no CAP_SYS_PTRACE).
proc_uid() {  # proc_uid <pid> <uid>
    mkdir -p "$WORK/proc/$1"; printf 'Name:\tjava\nUid:\t%s\t%s\t%s\t%s\n' "$2" "$2" "$2" "$2" >"$WORK/proc/$1/status"
}
uid_ss() {  # uid_ss <uid-field or empty>
    printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\nLISTEN 0 128 *:8080 *:* %s ino:1234 sk:5\n' "$1" >"$STATE/ss"
}
rm -rf "$WORK/proc"; proc_uid 1601 999; proc_uid 4242 998

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; uid_ss "uid:999"; run_hc
chk "no users(): matching uid proves origin: OK" has "CHECK network-ready OK"
chk "no users(): detail names the uid proof" has "by uid"
chk "no users(): exit 0" rc_is 0

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; uid_ss "uid:998"; run_hc
chk "no users(): uid mismatch: UNKNOWN" has "CHECK network-ready UNKNOWN"
chk "no users(): uid mismatch: exit 2" rc_is 2

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS" 1601; notify_block second.service notify "$GOOD_STATUS" 1602)"
proc_uid 1602 999; uid_ss "uid:999"; run_hc
chk "no users(): two candidates with the listener uid: UNKNOWN" has "CHECK network-ready UNKNOWN"
chk "no users(): ambiguity is named" has "ambiguous"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; uid_ss ""; run_hc
chk "no users(), no uid field: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS" 1601)"; proc_uid 1601 0; uid_ss "uid:0"; run_hc
chk "no users(): listener uid 0: UNKNOWN" has "CHECK network-ready UNKNOWN"

proc_uid 1601 999
set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; uid_ss "uid:999"; rm -rf "$WORK/proc/1601"; run_hc
chk "no users(): unreadable /proc status: UNKNOWN" has "CHECK network-ready UNKNOWN"
proc_uid 1601 999

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"
printf 'LISTEN 0 128 *:8080 *:* users:(("java",pid=1601,fd=9)) uid:998 ino:1\n' >"$STATE/ss"; run_hc
chk "pid proof wins over a mismatching uid: OK" has "CHECK network-ready OK"
printf 'LISTEN 0 128 *:8080 *:* users:(("java",pid=4242,fd=9)) uid:999 ino:1\n' >"$STATE/ss"; run_hc
chk "pid proof is not overridden by a matching uid: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state degraded "$(notify_block unifi.service notify "$GOOD_STATUS")"
printf 'broken.service loaded failed failed Broken\n' >"$STATE/failed"; run_hc
chk "degraded: exit 1" rc_is 1
chk "degraded: systemd FAIL naming the failed unit" has "CHECK systemd FAIL degraded, failed units: broken.service"

set_state starting "$(notify_block unifi.service notify "$GOOD_STATUS")"; run_hc
chk "starting: exit 1" rc_is 1
chk "starting: systemd FAIL" has "CHECK systemd FAIL still starting"

set_state running "$(plain_block)"; run_hc
chk "no notify unit with a status: network-ready UNKNOWN" has "CHECK network-ready UNKNOWN"
chk "no notify unit with a status: exit 2" rc_is 2

set_state running "$(notify_block unifi.service simple "$GOOD_STATUS")"; run_hc
chk "Type=simple with status JSON: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify '{"info":{"startedAt":1}}')"; run_hc
chk "status JSON without version: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify '{"version":"10.6.109"}')"; run_hc
chk "status JSON without info object: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify 'Ready to serve')"; run_hc
chk "non-JSON status text: UNKNOWN" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; : >"$STATE/list-fail"; run_hc
chk "systemctl list-units failing: UNKNOWN, never OK" has "CHECK network-ready UNKNOWN"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; : >"$STATE/systemctl-hang"
HC_TIMEOUT=1; start=$SECONDS; run_hc; elapsed=$((SECONDS - start)); unset HC_TIMEOUT
chk "hanging systemctl: bounded (took ${elapsed}s)" test "$elapsed" -lt 15
chk "hanging systemctl: systemd UNKNOWN" has "CHECK systemd UNKNOWN"
chk "hanging systemctl: exit 2" rc_is 2

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"
printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n' >"$STATE/ss"; run_hc
chk "8080 missing: inform-listener FAIL" has "CHECK inform-listener FAIL"
chk "8080 missing: exit 1" rc_is 1

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"
printf 'LISTEN 0 128 0.0.0.0:18080 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:4430 0.0.0.0:*\n' >"$STATE/ss"; run_hc
chk "port match is exact (18080, 4430 do not count)" bash -c "grep -qF 'CHECK inform-listener FAIL' '$OUT' && grep -qF 'CHECK https-listener FAIL' '$OUT'"

set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"; : >"$STATE/ss-fail"; run_hc
chk "ss failing: listeners UNKNOWN" has "CHECK https-listener UNKNOWN"

run_hc --bogus
chk "unknown argument: exit 64" rc_is 64
run_hc --help
chk "--help: exit 0 and usage" bash -c "[ $RC -eq 0 ] && grep -qF Usage '$OUT'"

# --- release-gate.sh ----------------------------------------------------------
# shellcheck source=../docker/lib/release-gate.sh
source "$REPO/docker/lib/release-gate.sh"
ALL_OK=(healthcheck-result=OK systemd=OK network-ready=OK inform-listener=OK https-listener=OK web-ui=OK inform-tcp=OK network-api-tcp=OK)
chk "gate_decide: all OK opens" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_decide ${ALL_OK[*]})\" = OPEN ]"
for i in "${!ALL_OK[@]}"; do
    id="${ALL_OK[$i]%%=*}"
    for st in UNKNOWN FAIL; do
        set -- "${ALL_OK[@]}"; set -- "${@:1:$i}" "$id=$st" "${@:$((i+2))}"
        res="$(gate_decide "$@")"; rc=$?
        chk "gate_decide: $id=$st closes" bash -c "[ $rc -eq 1 ] && [ '$res' = 'CLOSED $id=$st' ]"
    done
    set -- "${ALL_OK[@]}"; set -- "${@:1:$i}" "${@:$((i+2))}"
    res="$(gate_decide "$@")"; rc=$?
    chk "gate_decide: missing $id closes" bash -c "[ $rc -eq 1 ] && [ '$res' = 'CLOSED $id=MISSING' ]"
done

full="$(printf 'CHECK systemd OK x\nCHECK network-ready OK y\nCHECK inform-listener OK z\nCHECK https-listener OK w\nRESULT PASS\n')"
chk "gate_parse_checks: complete output" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_parse_checks \"\$1\" systemd network-ready https-listener | paste -sd' ')\" = 'systemd=OK network-ready=OK https-listener=OK' ]" _ "$full"
trunc="$(printf 'CHECK systemd OK x\nCHECK network-r')"
chk "gate_parse_checks: truncated output is UNKNOWN" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_parse_checks \"\$1\" network-ready)\" = 'network-ready=UNKNOWN' ]" _ "$trunc"
dup="$(printf 'CHECK systemd OK x\nCHECK systemd OK y\n')"
chk "gate_parse_checks: duplicated line is UNKNOWN" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_parse_checks \"\$1\" systemd)\" = 'systemd=UNKNOWN' ]" _ "$dup"
bad="$(printf 'CHECK systemd GREAT x\n')"
chk "gate_parse_checks: malformed state is UNKNOWN" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_parse_checks \"\$1\" systemd)\" = 'systemd=UNKNOWN' ]" _ "$bad"
chk "gate_parse_checks: empty output is UNKNOWN" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_parse_checks '' systemd)\" = 'systemd=UNKNOWN' ]"
chk "gate_detail: returns the detail text" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_detail \"\$1\" network-ready)\" = y ]" _ "$full"

PASS_OUT="$(printf 'CHECK systemd OK a\nCHECK network-ready OK b\nCHECK inform-listener OK c\nCHECK https-listener OK d\nRESULT PASS\n')"
hs() { gate_healthcheck_summary "$@"; }
chk "healthcheck summary: exit 0 + one RESULT PASS + all OK opens" test "$(hs 0 "$PASS_OUT")" = OK
chk "healthcheck summary: exit 1 with RESULT FAIL is FAIL" test "$(hs 1 "${PASS_OUT/RESULT PASS/RESULT FAIL}")" = "FAIL exit code 1"
chk "healthcheck summary: exit 2 with RESULT UNKNOWN is UNKNOWN" test "$(hs 2 "${PASS_OUT/RESULT PASS/RESULT UNKNOWN}")" = "UNKNOWN exit code 2 (RESULT UNKNOWN)"
chk "healthcheck summary: exit 1 with RESULT PASS is a closing contradiction" test "$(hs 1 "$PASS_OUT")" = 'FAIL exit 1 contradicts "RESULT PASS"'
chk "healthcheck summary: exit 2 with RESULT FAIL is a closing contradiction" test "$(hs 2 "${PASS_OUT/RESULT PASS/RESULT FAIL}")" = 'FAIL exit 2 contradicts "RESULT FAIL"'
chk "healthcheck summary: exit 1 with RESULT UNKNOWN is a closing contradiction" test "$(hs 1 "${PASS_OUT/RESULT PASS/RESULT UNKNOWN}")" = 'FAIL exit 1 contradicts "RESULT UNKNOWN"'
chk "healthcheck summary: exit 64 is a FAIL with its code" test "$(hs 64 "${PASS_OUT/RESULT PASS/RESULT FAIL}")" = "FAIL exit code 64"
chk "healthcheck summary: exit 2 with RESULT UNKNOWN keeps the gate closed" bash -c "source '$REPO/docker/lib/release-gate.sh'; ! gate_decide healthcheck-result=UNKNOWN systemd=OK network-ready=OK inform-listener=OK https-listener=OK web-ui=OK inform-tcp=OK network-api-tcp=OK >/dev/null"
chk "healthcheck summary: timeout closes (UNKNOWN)" test "$(hs 124 "$PASS_OUT")" = "UNKNOWN healthcheck timed out"
NO_RESULT="${PASS_OUT%RESULT PASS}"
chk "healthcheck summary: missing RESULT line closes" test "$(hs 0 "$NO_RESULT")" != OK
chk "healthcheck summary: duplicate RESULT PASS closes" test "$(hs 0 "$PASS_OUT"$'\n'"RESULT PASS")" != OK
chk "healthcheck summary: RESULT FAIL with exit 0 closes" test "$(hs 0 "${PASS_OUT/RESULT PASS/RESULT FAIL}")" != OK
chk "healthcheck summary: RESULT UNKNOWN closes" test "$(hs 2 "${PASS_OUT/RESULT PASS/RESULT UNKNOWN}")" != OK
chk "healthcheck summary: RESULT PASS contradicted by a FAIL check closes" test "$(hs 0 "${PASS_OUT/systemd OK a/systemd FAIL a}")" != OK
chk "healthcheck summary: RESULT PASS contradicted by an UNKNOWN extra check closes" test "$(hs 0 "$PASS_OUT"$'\nCHECK new-thing UNKNOWN x')" != OK
chk "healthcheck summary: required check missing closes" test "$(hs 0 "${PASS_OUT/CHECK systemd OK a$'\n'/}")" != OK
chk "healthcheck summary: duplicated required check closes" test "$(hs 0 "CHECK systemd OK again"$'\n'"$PASS_OUT")" != OK
chk "healthcheck summary: empty output closes" test "$(hs 0 '')" != OK
chk "healthcheck summary: an extra OK check does not close" test "$(hs 0 "$PASS_OUT"$'\nCHECK new-thing OK x')" = OK
chk "gate_publish_allowed: PUSH+SKIP is refused" bash -c "source '$REPO/docker/lib/release-gate.sh'; ! gate_publish_allowed true true false"
chk "gate_publish_allowed: explicit override permits it" bash -c "source '$REPO/docker/lib/release-gate.sh'; gate_publish_allowed true true true"
chk "gate_publish_allowed: validated push and unpushed skip are fine" bash -c "source '$REPO/docker/lib/release-gate.sh'; gate_publish_allowed true false false && gate_publish_allowed false true false"
chk "workflows never set SKIP_VALIDATION or the override" bash -c "! grep -rE 'SKIP_VALIDATION|ALLOW_UNVALIDATED_PUBLISH' '$REPO/.github'"
chk "--help directs publishing to the release workflow" bash -c "bash '$REPO/docker/build.sh' --help | grep -q 'publishing is owned by the release workflow'"
chk "README.md documents the direct-publish restriction" grep -q 'PUSH=true.*rejected' "$REPO/README.md"
chk "build.sh rejects direct publication before building" bash -c '
    output=$(PUSH=true bash "$1" 2>&1) && exit 1
    [[ "$output" == *"Direct publishing is disabled"* ]]
' _ "$REPO/docker/build.sh"
SUMMARY_OK="$(printf 'Failures : 0\nWarnings : 2\n')"
SUMMARY_FINDINGS="$(printf 'Failures : 3\nWarnings : 1\n')"
cls() { gate_classify_diagnostics "$@"; }
chk "diagnostics: clean run is ok" test "$(cls 0 "$SUMMARY_OK")" = "ok 0 2"
chk "diagnostics: classifier preserves failure and warning counts" test "$(cls 1 "$SUMMARY_FINDINGS")" = "ok 3 1"
chk "diagnostics: rc 2 (missing tools) is an error" test "$(cls 2 "$SUMMARY_OK")" = "error missing-tools"
chk "diagnostics: rc 139 (crash) is an error" test "$(cls 139 "$SUMMARY_OK")" = "error exit-139"
chk "diagnostics: rc 124 (timeout) is an error" test "$(cls 124 "$SUMMARY_OK")" = "error exit-124"
chk "diagnostics: rc 70 (internal error) is an error" test "$(cls 70 "$SUMMARY_OK")" = "error exit-70"
chk "diagnostics: rc 64 (usage) is an error" test "$(cls 64 "$SUMMARY_OK")" = "error exit-64"
chk "python3 3.9 is accepted" gate_python_version_ok 3.9
chk "python3 3.13 is accepted" gate_python_version_ok 3.13
chk "python3 4.0 is accepted" gate_python_version_ok 4.0
chk "python3 3.8 is refused" bash -c "source '$REPO/docker/lib/release-gate.sh'; ! gate_python_version_ok 3.8"
chk "an empty python3 version is refused" bash -c "source '$REPO/docker/lib/release-gate.sh'; ! gate_python_version_ok ''"
chk "a garbled python3 version is refused" bash -c "source '$REPO/docker/lib/release-gate.sh'; ! gate_python_version_ok 'Python 3.11'"
chk "diagnostics: no summary is an error" test "$(cls 0 'no summary here')" = "error no-summary"
chk "diagnostics: unparsable count is an error" test "$(cls 0 "$(printf 'Failures : many\nWarnings : 0\n')")" = "error unparsable"
chk "diagnostics: a lone Failures line without Warnings is no summary" test "$(cls 0 'Failures : 0')" = "error no-summary"
chk "diagnostics: a journal line mentioning Failures is not the summary" \
    test "$(cls 1 "$(printf '   | Failures: 0 reported by foo\nStarting\nFailures: 0\nretry\n%s' "$SUMMARY_FINDINGS")")" = "ok 3 1"
chk "diagnostics: two summary blocks are ambiguous" test "$(cls 1 "$SUMMARY_OK"$'\n'"$SUMMARY_FINDINGS")" = "error ambiguous-summary"
chk "diagnostics: a coloured summary is parsed" test "$(cls 1 "$(printf '  \033[90mFailures  :\033[0m \033[31m3\033[0m\n  \033[90mWarnings  :\033[0m \033[33m1\033[0m\n')")" = "ok 3 1"

# --- host probes ----------------------------------------------------------------
HP="$WORK/hostpath"; mkdir -p "$HP"
cat >"$HP/curl" <<'MOCK'
#!/usr/bin/env bash
[ -n "${MOCK_CURL_RC:-}" ] && exit "$MOCK_CURL_RC"
printf '%s' "${MOCK_CURL_CODE:-200}"
MOCK
chmod +x "$HP/curl"
probe() {  # probe <curl-code> <curl-rc>; ports point at a closed local port
    MOCK_CURL_CODE="$1" MOCK_CURL_RC="$2" PATH="$HP:$PATH" GATE_INFORM_PORT=1 GATE_NETWORK_API_PORT=1 \
        gate_host_probes 127.0.0.1
}
chk "host probe: HTTP 200 -> web-ui OK" bash -c "[[ \"\$1\" == *'CHECK web-ui OK'* ]]" _ "$(probe 200 '')"
chk "host probe: HTTP 502 -> web-ui FAIL" bash -c "[[ \"\$1\" == *'CHECK web-ui FAIL'* ]]" _ "$(probe 502 '')"
chk "host probe: curl error -> web-ui UNKNOWN" bash -c "[[ \"\$1\" == *'CHECK web-ui UNKNOWN'* ]]" _ "$(probe 000 7)"
chk "host probe: closed port -> inform-tcp FAIL" bash -c "[[ \"\$1\" == *'CHECK inform-tcp FAIL'* ]]" _ "$(probe 200 '')"
chk "host probe: no address -> all UNKNOWN" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_host_probes '' | grep -c UNKNOWN)\" = 3 ]"
if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket,sys,time
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(1); print(s.getsockname()[1], flush=True); time.sleep(10)' >"$WORK/port" &
    LPID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$WORK/port" ] && break; sleep 0.2; done
    PORT="$(cat "$WORK/port")"
    open="$(MOCK_CURL_CODE=200 PATH="$HP:$PATH" GATE_INFORM_PORT="$PORT" GATE_NETWORK_API_PORT="$PORT" gate_host_probes 127.0.0.1)"
    chk "host probe: listening port -> inform-tcp and network-api-tcp OK" bash -c "[[ \"\$1\" == *'CHECK inform-tcp OK'* && \"\$1\" == *'CHECK network-api-tcp OK'* ]]" _ "$open"
    kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null
fi

# --- compose parity and persistence comparison ------------------------------------
BUILD_SH="$REPO/docker/build.sh"
COMPOSE="$REPO/docker-compose.yaml"
arr_items() { sed -n "/^$1=(/,/^)/p" "$BUILD_SH" | sed '1d;$d' | sed 's/^ *//; s/"//g' | sort; }
compose_volumes() {
    sed -n '/^    volumes:/,/^    ports:/p' "$COMPOSE" | sed -n 's|^ *- \./data/[^:]*:\(/[^:]*\)$|\1|p' | sort
}
compose_tmpfs() { sed -n '/^    tmpfs:/,/^    environment:/p' "$COMPOSE" | sed -n 's|^ *- \(/.*\)$|\1|p' | sort; }
chk "compose volume targets are extracted" test -n "$(compose_volumes)"
chk "build.sh volume targets equal docker-compose.yaml" \
    test "$(arr_items COMPOSE_VOLUME_TARGETS)" = "$(compose_volumes)"
chk "build.sh tmpfs set equals docker-compose.yaml" \
    test "$(arr_items COMPOSE_TMPFS)" = "$(compose_tmpfs)"
chk "build.sh keeps the compose stop signal" bash -c "grep -q 'stop_signal: SIGRTMIN+3' '$COMPOSE' && grep -q -- '--stop-signal SIGRTMIN+3' '$BUILD_SH'"
chk "recreate test never touches UniFi databases" bash -c "! grep -E 'psql|mongosh|mongo ' '$BUILD_SH' | grep -v '^ *#' | grep -q ."
MOUNTS=(/persistent /data /var/lib/postgresql)
EV=$'uuid=u1\nsystem_ip=system_ip=192.0.2.10\nmarker:/persistent/.m=tok\nmarker:/data/.m=tok\ndatadir=mongodb /data/unifi/data/db\ndatadir=postgresql /var/lib/postgresql/14/apps\n'
pm() { gate_persistence_mismatch "$1" "$2" tok "${MOUNTS[@]}"; }
chk "persistence: identical state passes" test -z "$(pm "$EV" "$EV")"
chk "persistence: a new data directory name needs no code change" test -z "$(pm "${EV//apps/other}" "${EV//apps/other}")"
chk "persistence: changed uuid is a mismatch" test -n "$(pm "$EV" "${EV/uuid=u1/uuid=u2}")"
chk "persistence: vanished system_ip is a mismatch" test -n "$(pm "$EV" "${EV/system_ip=system_ip=192.0.2.10/system_ip=}")"
chk "persistence: vanished marker is a mismatch" test -n "$(pm "$EV" "${EV/marker:\/data\/.m=tok/marker:\/data\/.m=}")"
chk "persistence: missing before-evidence is a mismatch" test -n "$(pm "${EV/uuid=u1/uuid=}" "$EV")"
chk "persistence: fewer than two markers is a mismatch" test -n "$(pm "${EV/marker:\/data\/.m=tok$'\n'/}" "${EV/marker:\/data\/.m=tok$'\n'/}")"
chk "persistence: no active data directory is a mismatch" test -n "$(pm "${EV%%datadir=*}" "${EV%%datadir=*}")"
chk "persistence: data directory not active after recreate is a mismatch" test -n "$(pm "$EV" "${EV/datadir=mongodb \/data\/unifi\/data\/db/}")"
chk "persistence: data directory outside every mount is a mismatch" test -n "$(pm "${EV/\/var\/lib\/postgresql\/14\/apps/\/opt\/pg}" "${EV/\/var\/lib\/postgresql\/14\/apps/\/opt\/pg}")"
chk "persistence: a data directory that is active only after the recreate on no mount is a mismatch" test -n "$(pm "$EV" "${EV}datadir=postgresql /opt/new"$'\n')"
chk "persistence: a data directory that is active only after the recreate on a mount passes" test -z "$(pm "$EV" "${EV}datadir=postgresql /var/lib/postgresql/16/new"$'\n')"
# An ambiguous-cluster skip line and a found preseed marker prove nothing: the verdict ignores both.
chk "persistence: preseed marker or log wording alone cannot pass" test -n "$(pm $'uuid=u1\nsystem_ip=x\npreseed=/var/lib/postgresql/14/main/.uos_postgres_preseeded_v2\n' $'uuid=u1\nsystem_ip=x\npreseed=/var/lib/postgresql/14/main/.uos_postgres_preseeded_v2\n')"
chk "persistence: the verdict reads no entrypoint log or preseed marker" bash -c "! sed -n '/^gate_persistence_mismatch() {/,/^}/p' '$REPO/docker/lib/release-gate.sh' | grep -qE 'preseed|Already initialized|existing|unifi/data/db'"
chk "build.sh persistence gate path names no database path, preseed marker or log wording" bash -c "! sed -n '/^detect_active_data_dirs() {/,/^# Non-gating diagnostics output/p;/^validate_runtime_image() {/,/^}/p' '$BUILD_SH' | grep -v '^ *#' | grep -qE 'unifi/data/db|preseeded|Already initialized|\\(existing\\)|db_listing'"
chk "mount root: longest containing target wins" test "$(gate_mount_root /var/lib/postgresql/14/x /var/lib /var/lib/postgresql)" = /var/lib/postgresql
chk "mount root: unmounted path has none" test -z "$(gate_mount_root /opt/x /data)"

# gate_detect_data_dirs against a fake proc root: servers are found by process, not by lock file
FAKE="$WORK/fake"; mkdir -p "$FAKE/proc/101" "$FAKE/proc/102" "$FAKE/proc/103" "$FAKE/lock" "$FAKE/data/m/db" "$FAKE/data/stale"
printf '101\n/var/lib/postgresql/14/apps\n' >"$FAKE/lock/.s.PGSQL.5433.lock"
printf '999\n/var/lib/postgresql/14/dead\n' >"$FAKE/lock/.s.PGSQL.5434.lock"
printf '102\n' >"$FAKE/data/m/db/mongod.lock"
printf '998\n' >"$FAKE/data/stale/mongod.lock"
printf '/usr/lib/postgresql/14/bin/postgres\0-c\0x=y\0' >"$FAKE/proc/101/cmdline"
printf 'mongod\0--quiet\0' >"$FAKE/proc/102/cmdline"
printf 'postgres: 14/apps: checkpointer \0' >"$FAKE/proc/103/cmdline"
det() { GATE_PROC_ROOT="$FAKE/proc" GATE_PG_LOCK_GLOBS="${1:-$FAKE/lock/.s.PGSQL.*.lock}" GATE_DATA_SEARCH_ROOTS="${2:-$FAKE/data}" gate_detect_data_dirs; }
detected="$(det)"
chk "detect: live PostgreSQL via its lock file is reported" bash -c "grep -qxF 'postgresql /var/lib/postgresql/14/apps' <<<\"\$1\"" _ "$detected"
chk "detect: stale PostgreSQL lock is ignored" bash -c "! grep -q dead <<<\"\$1\"" _ "$detected"
chk "detect: live mongod via mongod.lock is reported" bash -c "grep -qxF 'mongodb $FAKE/data/m/db' <<<\"\$1\"" _ "$detected"
chk "detect: stale mongod.lock is ignored" bash -c "! grep -q stale <<<\"\$1\"" _ "$detected"
chk "detect: a retitled postgres child is not a server" bash -c "! grep -q '^server postgresql 103' <<<\"\$1\"" _ "$detected"
printf '/usr/lib/postgresql/14/bin/postgres\0-D\0/pg/data\0' >"$FAKE/proc/101/cmdline"
printf 'mongod\0--dbpath\0/data/x/db\0' >"$FAKE/proc/102/cmdline"
detected="$(det "$FAKE/none" "$FAKE/none")"
chk "detect: postgres -D without any lock file is reported" bash -c "grep -qxF 'postgresql /pg/data' <<<\"\$1\"" _ "$detected"
chk "detect: mongod --dbpath without mongod.lock is reported" bash -c "grep -qxF 'mongodb /data/x/db' <<<\"\$1\"" _ "$detected"
printf 'postgres\0-D/pg/glued\0' >"$FAKE/proc/101/cmdline"
chk "detect: -D<dir> glued form is reported" bash -c "grep -qxF 'postgresql /pg/glued' <<<\"\$1\"" _ "$(det "$FAKE/none" "$FAKE/none")"
printf 'storage:\n  dbPath: /cfg/db\n' >"$FAKE/mongod.conf"
printf 'mongod\0--config\0%s\0' "$FAKE/mongod.conf" >"$FAKE/proc/102/cmdline"
chk "detect: mongod config dbPath is reported" bash -c "grep -qxF 'mongodb /cfg/db' <<<\"\$1\"" _ "$(det "$FAKE/none" "$FAKE/none")"
# A dbpath that is a symlink into a mounted directory is reported by its real path; a real path outside every mount stays one.
mkdir -p "$FAKE/mnt/unifi/data/db" "$FAKE/outside/db" "$FAKE/usr/lib/unifi"
ln -sfn "$FAKE/mnt/unifi/data" "$FAKE/usr/lib/unifi/data"
printf 'postgres\0' >"$FAKE/proc/101/cmdline"
printf 'mongod\0--dbpath\0%s\0' "$FAKE/usr/lib/unifi/data/db" >"$FAKE/proc/102/cmdline"
detected="$(det "$FAKE/none" "$FAKE/none")"
chk "detect: a symlinked dbpath is reported by its real path" bash -c "grep -qxF 'mongodb $FAKE/mnt/unifi/data/db' <<<\"\$1\" && ! grep -q 'usr/lib/unifi' <<<\"\$1\"" _ "$detected"
real_ev="datadir=$(grep -m1 '^mongodb ' <<<"$detected")"
chk "persistence: a symlinked dbpath into a mount passes" test -z "$(gate_persistence_mismatch "${EV%%datadir=*}$real_ev" "${EV%%datadir=*}$real_ev" tok "$FAKE/mnt" /persistent /data)"
printf 'mongod\0--dbpath\0%s\0' "$FAKE/outside/db" >"$FAKE/proc/102/cmdline"
out_ev="datadir=$(det "$FAKE/none" "$FAKE/none" | grep -m1 '^mongodb ')"
chk "persistence: a real dbpath outside every mount still fails" test -n "$(gate_persistence_mismatch "${EV%%datadir=*}$out_ev" "${EV%%datadir=*}$out_ev" tok "$FAKE/mnt" /persistent /data)"
# A live server whose directory cannot be determined is reported unknown (and closes the gate).
printf 'postgres\0' >"$FAKE/proc/101/cmdline"
detected="$(det "$FAKE/none" "$FAKE/none")"
chk "detect: live postgres without -D or lock file is reported unknown" bash -c "grep -qxF 'server postgresql 101 unknown' <<<\"\$1\"" _ "$detected"
chk "persistence: an unknown server directory before the recreate closes the gate" test -n "$(pm "${EV}server=postgresql unknown"$'\n' "${EV}server=postgresql unknown"$'\n')"
chk "persistence: an unknown server directory after the recreate closes the gate" test -n "$(pm "$EV" "${EV}server=mongodb unknown"$'\n')"
chk "persistence: resolved servers keep the gate open" test -z "$(pm "${EV}server=mongodb /data/unifi/data/db"$'\n' "${EV}server=mongodb /data/unifi/data/db"$'\n')"

# --- digest binding ------------------------------------------------------------
# shellcheck source=../docker/lib/registry-version.sh
source "$REPO/docker/lib/registry-version.sh"
gate_json="$(gate_result_json arm64 6.0.1 "sha256:$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})")"
chk "gate_result_json: records a pass bound to the image ID" bash -c "jq -e '.result == \"passed\" and .arch == \"arm64\" and .version == \"6.0.1\" and .image_id == \"sha256:\" + (\"a\" * 64) and .diagnostics_pyz_sha256 == (\"b\" * 64)' <<<\"\$1\" >/dev/null" _ "$gate_json"
# --- build.sh publish path: latest is never pushed, manifests come from pushed digests ------
pub_calls() {  # pub_calls <digest...>: runs publish_manifests with a recording docker mock
    local fn
    fn="$(sed -n '/^publish_manifests() {/,/^}/p' "$REPO/docker/build.sh")"
    bash -c '
        docker() { printf "docker %s\n" "$*"; }
        log() { :; }; warn() { :; }; fatal() { echo "fatal: $*"; exit 1; }
        PUSH=true; IMAGE_NAME=img; VERSION=6.0.1
        arch_image_tags=(); arch_validation_results=(); arch_image_digests=()
        for d in "$@"; do arch_image_tags+=("img:6.0.1-x"); arch_validation_results+=(passed); arch_image_digests+=("$d"); done
        '"$fn"'
        publish_manifests' _ "$@"
}
pub_calls_missing() {  # two images but only one recorded digest
    local fn
    fn="$(sed -n '/^publish_manifests() {/,/^}/p' "$REPO/docker/build.sh")"
    bash -c '
        docker() { printf "docker %s\n" "$*"; }
        log() { :; }; warn() { :; }; fatal() { echo "fatal: $*"; exit 1; }
        PUSH=true; IMAGE_NAME=img; VERSION=6.0.1
        arch_image_tags=(t1 t2); arch_validation_results=(passed passed); arch_image_digests=(img@sha256:aaa)
        '"$fn"'
        publish_manifests'
}
chk "publish: a single-arch publish pushes the version tag only, never latest" bash -c "out=\"\$1\"; grep -q 'push img:6.0.1' <<<\"\$out\" && ! grep -q 'latest' <<<\"\$out\"" _ "$(pub_calls img@sha256:aaa)"
chk "publish: a multi-arch manifest is built from the pushed digests" bash -c "grep -qxF 'docker manifest create img:6.0.1 img@sha256:aaa img@sha256:bbb' <<<\"\$1\"" _ "$(pub_calls img@sha256:aaa img@sha256:bbb)"
chk "publish: a multi-arch publish never touches latest" bash -c "! grep -q 'latest' <<<\"\$1\"" _ "$(pub_calls img@sha256:aaa img@sha256:bbb)"
chk "publish: a missing digest stops the publish before any push" bash -c "grep -q '^fatal: Digest tracking mismatch' <<<\"\$1\" && ! grep -q '^docker' <<<\"\$1\"" _ "$(pub_calls_missing)"
chk "build.sh: the push re-checks the image ID against the gate record" grep -q 'is not the gate-validated' "$REPO/docker/build.sh"
# --- failure evidence capture ---------------------------------------------------------------
# A mock docker runs the in-container command locally against the mock ss/systemctl.
cat >"$MOCK/docker" <<'MOCK'
#!/usr/bin/env bash
[ "$1" = exec ] || exit 0
shift 2
exec "$@"
MOCK
printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$HC" >"$MOCK/healthcheck"
chmod +x "$MOCK/docker" "$MOCK/healthcheck"
set_state running "$(notify_block unifi.service notify "$GOOD_STATUS")"
EVID="$WORK/evid"; mkdir -p "$EVID"
env -i PATH="$MOCK:/usr/bin:/bin" MOCK_STATE="$STATE" HEALTHCHECK_PROC_ROOT="$WORK/proc" "$BASH_BIN" -c \
    "$(sed -n '/^capture_gate_evidence() {/,/^}/p' "$REPO/docker/build.sh"); capture_gate_evidence c '$EVID/p'" >/dev/null 2>&1
chk "evidence: ss -tlnpeH output is saved" grep -q 'pid=1601' "$EVID/p-ss-tlnpeH.txt"
chk "evidence: ss -tlneH output is saved" test -s "$EVID/p-ss-tlneH.txt"
chk "evidence: systemctl show lists the unit properties" grep -q '^MainPID=1601' "$EVID/p-systemctl-show.txt"
chk "evidence: the notify candidate's MainPID is recorded" grep -q '^== unifi.service MainPID 1601' "$EVID/p-notify-uids.txt"
chk "evidence: the full healthcheck output and exit code are saved" bash -c "grep -q '^RESULT ' '$EVID/p-healthcheck.txt' && grep -q '^exit code: ' '$EVID/p-healthcheck.txt'"
chk "evidence: preserve_failure captures it for a running container" bash -c "sed -n '/^preserve_failure() {/,/^}/p' '$REPO/docker/build.sh' | grep -q 'capture_gate_evidence'"
EVID_FAIL="$WORK/evid-unhealthy"; mkdir -p "$EVID_FAIL"
set_state degraded "$(notify_block unifi.service notify "$GOOD_STATUS")"
env -i PATH="$MOCK:/usr/bin:/bin" MOCK_STATE="$STATE" HEALTHCHECK_PROC_ROOT="$WORK/proc" "$BASH_BIN" -c \
    "$(sed -n '/^capture_gate_evidence() {/,/^}/p' "$REPO/docker/build.sh"); set -e; capture_gate_evidence c '$EVID_FAIL/p'; : > '$EVID_FAIL/continued'" \
    >/dev/null 2>&1
chk "evidence: unhealthy healthcheck status is recorded under errexit" grep -q '^exit code: 1$' "$EVID_FAIL/p-healthcheck.txt"
chk "evidence: remaining captures continue after unhealthy healthcheck" test -f "$EVID_FAIL/continued"
EVID2="$WORK/evid2"; mkdir -p "$EVID2"
env -i PATH="$MOCK:/usr/bin:/bin" "$BASH_BIN" -c \
    "$(sed -n '/^capture_pg_layout() {/,/^}/p' "$REPO/docker/build.sh"); capture_pg_layout c '$EVID2/p'" >/dev/null 2>&1
chk "evidence: the PostgreSQL layout file has its sections" grep -q '^== established connections' "$EVID2/p-postgres-layout.txt"
# --- progress lines while waiting -----------------------------------------------------------
PROG_CHECKS="$(printf 'CHECK systemd OK system state running\nCHECK network-ready UNKNOWN no process is known to own TCP 8080\n')"
PROG_OUT="$(gate_blocking_lines "$PROG_CHECKS" "UNKNOWN exit code 2 (RESULT UNKNOWN)" healthcheck-result=UNKNOWN systemd=OK network-ready=UNKNOWN web-ui=FAIL)"
chk "progress: names a blocking check with state and detail" grep -qxF 'network-ready UNKNOWN no process is known to own TCP 8080' <<<"$PROG_OUT"
chk "progress: the summary line carries the healthcheck reason" grep -qxF 'healthcheck-result UNKNOWN exit code 2 (RESULT UNKNOWN)' <<<"$PROG_OUT"
chk "progress: a check without a result line says so" grep -qxF 'web-ui FAIL no result' <<<"$PROG_OUT"
chk "progress: OK checks are not listed" bash -c "! grep -q '^systemd ' <<<\"\$1\"" _ "$PROG_OUT"
chk "progress: output is the only effect, the decision is unchanged" bash -c "source '$REPO/docker/lib/release-gate.sh'; gate_blocking_lines '' x network-ready=UNKNOWN >/dev/null; [ \"\$(gate_decide network-ready=UNKNOWN)\" = 'CLOSED healthcheck-result=MISSING' ]"
WG_OUT="$WORK/wait-gate.out"
WG_SCRIPT="$WORK/wait-gate.sh"
{
    printf 'source %q\n' "$REPO/docker/lib/release-gate.sh"
    cat <<'STUBS'
log() { printf '%s\n' "$*"; }; warn() { log "$@"; }; error() { log "$@"; }
fatal() { log "FATAL $*"; exit 1; }
get_container_state() { echo running; }; print_container_state() { :; }; preserve_failure() { :; }
docker() { case "$1" in exec) printf 'CHECK systemd OK ready\nCHECK network-ready UNKNOWN no owner of TCP 8080\n'; return 1;; *) echo 10.0.0.2;; esac; }
timeout() { shift; "$@"; }
gate_host_probes() { printf 'CHECK web-ui FAIL https answered 502\n'; }
sleep() { SECONDS=$(( SECONDS + 10 )); }
STUBS
    extract_function "$BUILD_SH" wait_for_gate
    printf 'wait_for_gate c amd64 initial 100\n'
} >"$WG_SCRIPT"
"$BASH_BIN" "$WG_SCRIPT" >"$WG_OUT" 2>&1
chk "progress: wait_for_gate logs blocking checks while waiting" grep -q 'release gate still closed (initial, .*s of 100s)' "$WG_OUT"
chk "progress: the log names the blocking checks" grep -q 'network-ready UNKNOWN no owner of TCP 8080' "$WG_OUT"
chk "progress: repeats at the interval, not on every poll" bash -c "n=\$(grep -c 'release gate still closed' '$WG_OUT'); [ \"\$n\" -ge 2 ] && [ \"\$n\" -le 4 ]"
chk "progress: the timeout still fails the gate" grep -q 'FATAL Validation failed: release gate closed after 100s' "$WG_OUT"
chk "evidence: the PostgreSQL layout capture is read-only and bounded" bash -c "fn=\$(sed -n '/^capture_pg_layout() {/,/^}/p' '$REPO/docker/build.sh'); grep -q 'timeout 40' <<<\"\$fn\" && grep -q 'pg_lsclusters' <<<\"\$fn\" && ! grep -qE 'psql|pg_ctl|pg_createcluster|pg_dropcluster|rm |mv ' <<<\"\$fn\""
chk "evidence: preserve_failure saves the PostgreSQL layout" bash -c "sed -n '/^preserve_failure() {/,/^}/p' '$REPO/docker/build.sh' | grep -q 'capture_pg_layout'"
# --- unclean shutdown classification ------------------------------------------------------
UC_CLEAN=$'Dec 09 19:59:24 h mongodb[623]: MongoDB repair not needed, starting normally\nDec 09 19:59:25 h systemd[1]: Started repair-cache.service.\n2025-12-09 19:59:26.1 UTC [1] LOG:  database system is ready to accept connections'
chk "unclean: a clean journal prints nothing" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ -z \"\$(gate_unclean_shutdown \"\$1\")\" ]" _ "$UC_CLEAN"
chk "unclean: empty evidence prints nothing" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ -z \"\$(gate_unclean_shutdown '')\" ]"
for uc_marker in 'Detected unclean MongoDB shutdown' 'Starting repair' 'was not properly shut down' 'database system was interrupted'; do
    chk "unclean: marker '$uc_marker' is matched" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ \"\$(gate_unclean_shutdown \"\$1\")\" = \"\$2\" ]" _ "$UC_CLEAN"$'\n'"x mongodb[631]: $uc_marker... y" "$uc_marker"
done
chk "unclean: 'repair not needed' alone does not match" bash -c "source '$REPO/docker/lib/release-gate.sh'; [ -z \"\$(gate_unclean_shutdown 'mongodb[9]: MongoDB repair not needed')\" ]"
printf 'Results: %d passed, %d failed\n' "$N_PASS" "$N_FAIL"
[ "$N_FAIL" -eq 0 ]
