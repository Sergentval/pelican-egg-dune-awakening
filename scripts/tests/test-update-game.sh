#!/bin/bash
# Regression harness for scripts/update-game.sh.
#
#   bash scripts/tests/test-update-game.sh
#
# No SteamCMD, no network: steamcmd, curl and the OCI install step are all
# mock executables inside a throwaway $BASE layout. What is under test is the
# orchestration logic itself — when SteamCMD is invoked, when extraction
# follows, and which failures must never block a boot.
#
# Runs on any Linux box with bash, flock and timeout. Windows Git Bash lacks
# flock; use the egg's VPS or a container.

set -u

HERE="$(dirname "$(readlink -f "$0")")"
REPO_SCRIPTS="$(dirname "$HERE")"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n     %s\n' "$1" "$2"; }

check() {
  local name=$1 cond=$2 detail=${3:-}
  if [ "$cond" = "0" ]; then ok "$name"; else bad "$name" "$detail"; fi
}

# --------------------------------------------------------------------------
# Fixture builder: a minimal $BASE layout with the real scripts copied in,
# plus mock executables for everything external.
# --------------------------------------------------------------------------
# Args: $1=name  Sets global B (the base dir) and MOCKDIR.
build_fixture() {
  B="$TMP/$1"
  MOCKDIR="$B/mock"
  mkdir -p "$B/scripts/bin" "$B/steamcmd/linux64" "$B/server/steamapps" "$B/logs" "$MOCKDIR"

  cp "$REPO_SCRIPTS/update-game.sh" "$REPO_SCRIPTS/lib.sh" "$REPO_SCRIPTS/check-game-build.sh" "$B/scripts/"

  # patchelf: presence is all update-game.sh checks.
  printf '#!/bin/bash\nexit 0\n' > "$B/scripts/bin/patchelf"
  chmod +x "$B/scripts/bin/patchelf"

  # steamcmd mock: records argv, prints Success unless MOCK_STEAMCMD_BEHAVIOUR
  # says otherwise. Behaviour modes: success / fail / silent (exit 0 without
  # the Success line — SteamCMD really does this on some command errors).
  cat > "$B/steamcmd/linux64/steamcmd" <<'MOCK'
#!/bin/bash
echo "$*" >> "$MOCK_STEAMCMD_ARGS"
case "${MOCK_STEAMCMD_BEHAVIOUR:-success}" in
  success)
    appid=""
    prev=""
    for a in "$@"; do
      [ "$prev" = "+app_update" ] && appid=$a
      prev=$a
    done
    echo "Success! App '${appid}' fully installed."
    exit 0
    ;;
  fail)
    echo "ERROR! Failed to install app (network error)"
    exit 8
    ;;
  silent)
    echo "Loading Steam API...OK"
    exit 0
    ;;
esac
MOCK
  chmod +x "$B/steamcmd/linux64/steamcmd"
  export MOCK_STEAMCMD_ARGS="$MOCKDIR/steamcmd.args"

  # curl mock: behaviour via MOCK_CURL_MODE = ok / fail / empty.
  mkdir -p "$B/mockbin"
  cat > "$B/mockbin/curl" <<'MOCK'
#!/bin/bash
case "${MOCK_CURL_MODE:-ok}" in
  ok)    cat "$MOCK_CURL_JSON" 2>/dev/null ;;
  empty) exit 0 ;;
  fail|*) exit 7 ;;
esac
MOCK
  chmod +x "$B/mockbin/curl"

  # install.sh replacement: records that extraction ran.
  cat > "$MOCKDIR/install-mock.sh" <<'MOCK'
#!/bin/bash
echo "extract ran for $1" >> "$MOCK_INSTALL_RAN"
[ -z "${MOCK_INSTALL_FAIL:-}" ]
MOCK
  chmod +x "$MOCKDIR/install-mock.sh"
  export MOCK_INSTALL_RAN="$MOCKDIR/install.ran"

  # Published-build fixture: branch layout copied from the real api.steamcmd.net
  # response shape (see test-check-game-build.sh).
  cat > "$MOCKDIR/app_info.json" <<'EOF'
{"data": {"4754530": {"depots": {"branches": {
  "internal": {"buildid": "99999999", "pwdrequired": "1"},
  "public":   {"buildid": "27097813", "timeupdated": "1789671657"}
}}}}}
EOF
  export MOCK_CURL_JSON="$MOCKDIR/app_info.json"
}

write_manifest() {
  local buildid=$1
  cat > "$B/server/steamapps/appmanifest_4754530.acf" <<EOF
"AppState"
{
	"appid"		"4754530"
	"buildid"		"$buildid"
}
EOF
}

run_update() {
  env -i PATH="$B/mockbin:/usr/bin:/bin" HOME="$B" \
    MOCK_STEAMCMD_ARGS="$MOCK_STEAMCMD_ARGS" \
    MOCK_STEAMCMD_BEHAVIOUR="${MOCK_STEAMCMD_BEHAVIOUR:-success}" \
    MOCK_CURL_MODE="${MOCK_CURL_MODE:-ok}" \
    MOCK_CURL_JSON="$MOCK_CURL_JSON" \
    MOCK_INSTALL_RAN="$MOCK_INSTALL_RAN" \
    MOCK_INSTALL_FAIL="${MOCK_INSTALL_FAIL:-}" \
    DUNE_AUTO_UPDATE="${DUNE_AUTO_UPDATE:-1}" \
    DUNE_BUILD_CHECK_URL="${DUNE_BUILD_CHECK_URL:-}" \
    SRCDS_APPID="${SRCDS_APPID:-}" \
    DUNE_UPDATE_INSTALL_SCRIPT="$MOCKDIR/install-mock.sh" \
    bash "$B/scripts/update-game.sh" "$B" > "$MOCKDIR/out.log" 2>&1
}

status_result() {
  sed -n 's/.*"result":"\([^"]*\)".*/\1/p' "$B/server/state/update-game.json" 2>/dev/null
}

echo "update-game.sh"

# --- 1. current build: SteamCMD must not run -------------------------------
build_fixture current
write_manifest 27097813
run_update
rc=$?
check "current: exits 0" "$([ $rc -eq 0 ]; echo $?)"
check "current: SteamCMD not invoked" "$([ ! -s "$MOCK_STEAMCMD_ARGS" ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
check "current: extraction not run" "$([ ! -e "$MOCK_INSTALL_RAN" ]; echo $?)"
[ "$(status_result)" = "current" ]; check "current: status json says current" "$?" "got '$(status_result)'"

# --- 2. behind: SteamCMD + extraction run, in that order -------------------
build_fixture behind
write_manifest 26000000
unset DUNE_AUTO_UPDATE MOCK_CURL_MODE MOCK_STEAMCMD_BEHAVIOUR MOCK_INSTALL_FAIL
run_update
rc=$?
check "behind: exits 0" "$([ $rc -eq 0 ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
grep -q '+app_update 4754530' "$MOCK_STEAMCMD_ARGS" 2>/dev/null
check "behind: SteamCMD invoked for the right app" "$?" "$(cat "$MOCK_STEAMCMD_ARGS" 2>/dev/null)"
check "behind: extraction ran" "$([ -e "$MOCK_INSTALL_RAN" ]; echo $?)"
grep -q 'linux' "$MOCK_STEAMCMD_ARGS" 2>/dev/null
check "behind: forces the linux platform" "$?" "$(cat "$MOCK_STEAMCMD_ARGS")"
[ "$(status_result)" = "updated" ]; check "behind: status json says updated" "$?" "got '$(status_result)'"

# --- 3. build lookup unavailable: SteamCMD still decides -------------------
build_fixture noapi
write_manifest 26000000
MOCK_CURL_MODE=fail
run_update
grep -q '+app_update' "$MOCK_STEAMCMD_ARGS" 2>/dev/null
check "api down: SteamCMD invoked anyway" "$?" "$(cat "$MOCKDIR/out.log")"
check "api down: extraction ran" "$([ -e "$MOCK_INSTALL_RAN" ]; echo $?)"

# --- 4. lookup disabled: same, without touching the network -----------------
build_fixture apioff
write_manifest 26000000
MOCK_CURL_MODE=fail
DUNE_BUILD_CHECK_URL=off run_update
unset DUNE_BUILD_CHECK_URL
grep -q '+app_update' "$MOCK_STEAMCMD_ARGS" 2>/dev/null
check "api off: SteamCMD invoked" "$?" "$(cat "$MOCKDIR/out.log")"

# --- 5. SteamCMD fails: boot continues, extraction does not run -------------
build_fixture steamfail
write_manifest 26000000
MOCK_STEAMCMD_BEHAVIOUR=fail
MOCK_CURL_MODE=ok
unset DUNE_AUTO_UPDATE
run_update
rc=$?
check "steamcmd failure: boot not blocked (exit 0)" "$([ $rc -eq 0 ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
check "steamcmd failure: extraction NOT run" "$([ ! -e "$MOCK_INSTALL_RAN" ]; echo $?)"
[ "$(status_result)" = "steamcmd-failed" ]; check "steamcmd failure: status json" "$?" "got '$(status_result)'"

# --- 6. SteamCMD exit 0 without the Success line: treat as failure ----------
build_fixture silentfail
write_manifest 26000000
MOCK_STEAMCMD_BEHAVIOUR=silent
run_update
rc=$?
check "silent failure: boot not blocked" "$([ $rc -eq 0 ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
check "silent failure: extraction NOT run" "$([ ! -e "$MOCK_INSTALL_RAN" ]; echo $?)"
[ "$(status_result)" = "steamcmd-unsuccessful" ]; check "silent failure: status json" "$?" "got '$(status_result)'"

# --- 7. extraction failure: boot IS blocked ---------------------------------
build_fixture extractfail
write_manifest 26000000
unset MOCK_STEAMCMD_BEHAVIOUR
MOCK_CURL_MODE=ok
MOCK_INSTALL_FAIL=1 run_update
rc=$?
check "extract failure: non-zero exit blocks the boot" "$([ $rc -ne 0 ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
[ "$(status_result)" = "extract-failed" ]; check "extract failure: status json" "$?" "got '$(status_result)'"

# --- 8. opt-out: nothing runs at all ----------------------------------------
build_fixture disabled
write_manifest 26000000
unset MOCK_INSTALL_FAIL MOCK_STEAMCMD_BEHAVIOUR
DUNE_AUTO_UPDATE=0 run_update
rc=$?
check "disabled: exits 0" "$([ $rc -eq 0 ]; echo $?)"
check "disabled: SteamCMD not invoked" "$([ ! -s "$MOCK_STEAMCMD_ARGS" ]; echo $?)"
[ "$(status_result)" = "disabled" ]; check "disabled: status json" "$?" "got '$(status_result)'"

# --- 9. patchelf missing: skip the update, boot the old build ---------------
build_fixture nopatchelf
write_manifest 26000000
rm -f "$B/scripts/bin/patchelf"
unset DUNE_AUTO_UPDATE
run_update
rc=$?
check "no patchelf: boot not blocked" "$([ $rc -eq 0 ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
check "no patchelf: SteamCMD not invoked" "$([ ! -s "$MOCK_STEAMCMD_ARGS" ]; echo $?)"
[ "$(status_result)" = "patchelf-missing" ]; check "no patchelf: status json" "$?" "got '$(status_result)'"

# --- 10. bad app id: refuse before touching anything ------------------------
build_fixture badapp
write_manifest 26000000
MOCK_CURL_MODE=ok
SRCDS_APPID=12345 run_update
rc=$?
unset SRCDS_APPID
check "bad appid: boot not blocked" "$([ $rc -eq 0 ]; echo $?)" "$(cat "$MOCKDIR/out.log")"
check "bad appid: SteamCMD not invoked" "$([ ! -s "$MOCK_STEAMCMD_ARGS" ]; echo $?)"
[ "$(status_result)" = "bad-appid" ]; check "bad appid: status json" "$?" "got '$(status_result)'"

echo
printf 'passed: %d  failed: %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
