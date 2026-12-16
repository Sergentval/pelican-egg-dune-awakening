#!/bin/bash
# update-game.sh BASE_DIR
#
# Boot-time updater for operators who want Restart to mean "update, then
# boot". The stock egg intentionally updates only on Reinstall; this stage
# makes updates happen at boot instead. It runs BEFORE any service starts,
# so live player processes are never overwritten underneath a running server.
#
# Behaviour:
#   - DUNE_AUTO_UPDATE=1 (the egg default): update when boot starts.
#   - DUNE_AUTO_UPDATE=0: no-op; the old Reinstall-only behaviour remains.
#   - Uses steamcmd/linux64/steamcmd directly. The 32-bit steamcmd.sh shim is
#     not usable in the runtime image, but current SteamCMD ships a working
#     linux64 binary and it accepts the same command-line commands.
#   - Uses the lightweight published-build check only as a shortcut. If that
#     lookup is disabled or unavailable, SteamCMD itself is still invoked;
#     Steam is the authoritative answer.
#   - If SteamCMD fails, the boot continues with the previously extracted
#     binaries. The depot download may be partial, but extracted/ was not
#     touched yet, so the old server remains internally consistent.
#   - install.sh runs only after SteamCMD reports success. Failure there is
#     fatal for this boot because extracted/ may contain a mixed generation.

# Pure helpers are defined before main so tests can source this file without
# touching lib.sh, the filesystem layout, SteamCMD, or the network.

update_truthy() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

# SteamCMD exits 0 for some command failures, so require its explicit success
# line as well as a zero process status.
steamcmd_reported_success() {
  local appid=$1 logfile=$2
  [ -r "$logfile" ] || return 1
  grep -aF "Success! App '$appid'" "$logfile" >/dev/null 2>&1
}

write_update_status() {
  local result=$1 installed=${2:-} published=${3:-} file=$4
  printf '{"result":"%s","installed":"%s","published":"%s","checked_at":"%s"}\n' \
    "$result" "$installed" "$published" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$file" 2>/dev/null || true
}

main() {
  local base="${1:-${DUNE_BASE_DIR:-/home/container}}"
  export SOURCE="update"
  # shellcheck source=/dev/null
  source "$(dirname "$(readlink -f "$0")")/lib.sh" "$base"
  # shellcheck source=/dev/null
  source "$(dirname "$(readlink -f "$0")")/check-game-build.sh"

  local appid="${SRCDS_APPID:-4754530}"
  case "$appid" in
    4754530|3104830) ;;
    *)
      warn "auto-update cannot run: SRCDS_APPID must be 4754530 or 3104830, got '$appid'"
      write_update_status "bad-appid" "" "" "$STATE/update-game.json"
      return 0
      ;;
  esac

  if ! update_truthy "${DUNE_AUTO_UPDATE:-1}"; then
    log "auto-update disabled (DUNE_AUTO_UPDATE=0); booting the installed build"
    write_update_status "disabled" "" "" "$STATE/update-game.json"
    return 0
  fi

  local steamcmd="${DUNE_STEAMCMD_BIN:-$BASE/steamcmd/linux64/steamcmd}"
  if [ ! -x "$steamcmd" ]; then
    warn "auto-update cannot run: $steamcmd is missing or not executable"
    warn "booting the installed build; Reinstall remains the fallback update path"
    write_update_status "steamcmd-missing" "" "" "$STATE/update-game.json"
    return 0
  fi

  # The runtime image deliberately does not carry patchelf. The egg install
  # script copies the install-container binary into scripts/bin/ exactly for
  # this boot-time extraction path.
  if [ -x "$SCRIPTS/bin/patchelf" ]; then
    export PATH="$SCRIPTS/bin:$PATH"
  fi
  if ! command -v patchelf >/dev/null 2>&1; then
    warn "auto-update cannot run: patchelf is missing from the runtime"
    warn "expected $SCRIPTS/bin/patchelf (copied by the updated egg install)"
    warn "booting the installed build; Reinstall remains the fallback update path"
    write_update_status "patchelf-missing" "" "" "$STATE/update-game.json"
    return 0
  fi

  mkdir -p "$STATE"
  # Serialise update attempts inside the container. Wings should never run two
  # boot pipelines at once, but a cheap flock is better than trusting lifecycle
  # edge cases while rewriting a multi-GB depot.
  exec 9>"$STATE/update-game.lock"
  if ! flock -n 9; then
    warn "another update-game instance holds $STATE/update-game.lock; skipping"
    write_update_status "locked" "" "" "$STATE/update-game.json"
    return 0
  fi

  local manifest="$BASE/server/steamapps/appmanifest_${appid}.acf"
  local url="${DUNE_BUILD_CHECK_URL:-https://api.steamcmd.net/v1/info/APPID}"
  local installed="" published="" reason=""

  installed=$(manifest_buildid "$manifest") || installed=""
  if [ "$url" = "off" ]; then
    reason="published-build lookup disabled; asking Steam directly"
  elif [ -z "$installed" ]; then
    reason="installed build unknown; asking Steam to repair/update"
  else
    url="${url//APPID/$appid}"
    published=$(curl -fsSL --max-time "${BUILD_CHECK_TIMEOUT:-20}" "$url" 2>/dev/null \
      | published_buildid_from_json "$appid") || published=""
    if [ -n "$published" ] && [ "$installed" = "$published" ]; then
      log "game build is current ($installed); skipping SteamCMD"
      write_update_status "current" "$installed" "$published" "$STATE/update-game.json"
      return 0
    fi
    if [ -n "$published" ]; then
      reason="installed build $installed is behind published build $published"
    else
      reason="published-build lookup unavailable; asking Steam directly"
    fi
  fi

  log "auto-update starting: $reason"
  log "the server is still in pre-start; no live game process is being modified"

  local steam_user="${STEAM_USER:-anonymous}"
  local -a cmd=(
    "$steamcmd"
    "+@sSteamCmdForcePlatformType" "linux"
    "+force_install_dir" "$BASE/server"
    "+login" "$steam_user"
  )
  if [ -n "${STEAM_PASS:-}" ]; then
    cmd+=("${STEAM_PASS}")
    if [ -n "${STEAM_AUTH:-}" ]; then
      cmd+=("${STEAM_AUTH}")
    fi
  fi
  cmd+=("+app_update" "$appid")
  if update_truthy "${DUNE_UPDATE_VALIDATE:-0}"; then
    cmd+=("validate")
  fi
  cmd+=("+quit")

  local timeout_secs="${DUNE_UPDATE_TIMEOUT_SECONDS:-3600}"
  case "$timeout_secs" in
    ''|*[!0-9]*)
      warn "invalid DUNE_UPDATE_TIMEOUT_SECONDS '$timeout_secs'; using 3600"
      timeout_secs=3600
      ;;
  esac

  mkdir -p "$LOGS"
  local update_log="$LOGS/update-game.log"
  local rc=0
  timeout "$timeout_secs" env HOME="$BASE" "${cmd[@]}" 2>&1 | tee "$update_log"
  rc=${PIPESTATUS[0]}

  if [ "$rc" -ne 0 ]; then
    warn "SteamCMD exited with status $rc before the update completed"
    warn "booting the previously extracted build; Reinstall remains available"
    write_update_status "steamcmd-failed" "$installed" "$published" "$STATE/update-game.json"
    return 0
  fi
  if ! steamcmd_reported_success "$appid" "$update_log"; then
    warn "SteamCMD did not report Success for app $appid; treating the update as failed"
    warn "booting the previously extracted build; Reinstall remains available"
    write_update_status "steamcmd-unsuccessful" "$installed" "$published" "$STATE/update-game.json"
    return 0
  fi

  local updated=""
  updated=$(manifest_buildid "$manifest") || updated=""
  log "SteamCMD depot update finished (manifest build ${updated:-unknown}); extracting OCI images"

  local install_script="${DUNE_UPDATE_INSTALL_SCRIPT:-$SCRIPTS/install.sh}"
  local install_rc=0
  bash "$install_script" "$BASE" || install_rc=$?
  if [ "$install_rc" -ne 0 ]; then
    warn "extraction/patchelf failed with status $install_rc after the depot update"
    warn "not starting potentially mixed binaries; fix the error and restart"
    write_update_status "extract-failed" "$updated" "$published" "$STATE/update-game.json"
    return "$install_rc"
  fi

  log "auto-update complete; continuing the normal boot pipeline"
  write_update_status "updated" "$updated" "$published" "$STATE/update-game.json"
  return 0
}

# Sourced by tests: define the helpers, run nothing.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
