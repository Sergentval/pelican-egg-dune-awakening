#!/bin/bash
# Pelican / Wings entrypoint for Dune: Awakening.
#
# This is THIS REPO's contribution — it replaces AMP's PreStartStages with
# a single foreground command that Pelican Wings can launch.
#
# Sequence matches upstream duneawakeningstart.json:
#   prestart → start-pg → migrate-db → start-mq-admin → start-mq-game
#   → start-text-router → start-mock-k8s → start-director → start-gateway
#   → console.sh (foreground, traps SIGTERM/SIGINT)
#
# UE5 instances are NOT started here — mock-k8s spawns them on demand
# from $STATE/ondemand.ini's AlwaysWarmMaps list.
#
# Prerequisites set up by the install script + Dockerfile:
#   - Funcom OCI depot extracted under /home/container/extracted/
#   - CubeCoders scripts at /home/container/scripts/
#   - /var/run/secrets/kubernetes.io/serviceaccount/ exists and is writable
#     by the `container` user (provisioned in the Dockerfile)

set -euo pipefail

BASE="${DUNE_BASE_DIR:-/home/container}"
export DUNE_BASE_DIR="$BASE"
cd "$BASE"

# Sourced for run_boot_stage / die_config / EX_CONFIG: a stage that rejects the
# operator's configuration must hold, not hand Wings a crash to "repair" by
# recreating the container with the same bad input. Every load-time read in
# lib.sh is guarded by a file test, so this is safe before prestart has run.
SOURCE="entrypoint"
export SOURCE
# shellcheck source=/dev/null
source "$BASE/scripts/lib.sh" "$BASE"

# Sanity: the runtime image must pre-create the K8s ServiceAccount mount.
# AMP does this via a root-run customstart.sh hook; we do it in the
# Dockerfile so the path already exists when the unprivileged container
# user takes over.
SA_DIR="/var/run/secrets/kubernetes.io/serviceaccount"
if [ ! -d "$SA_DIR" ] || [ ! -w "$SA_DIR" ]; then
    echo "[entrypoint] [ERROR] $SA_DIR missing or not writable." >&2
    echo "[entrypoint] [ERROR] Your runtime Docker image must pre-create this" >&2
    echo "[entrypoint] [ERROR] directory with container-user ownership (see docker/Dockerfile)." >&2
    # Same verdict as the stages below: a wrong image is not fixed by being
    # started again, so hold rather than feed Wings a crash to loop on.
    hold_for_operator "entrypoint"
fi

# Generate a stable mock-k8s ServiceAccount bearer token on first boot.
# mock-k8s-go validates the token against the regex ServerId=([A-Za-z0-9_+/=\-]+)
# (baked into the binary as a holdover from CubeCoders' anti-tamper check).
# Any string matching that prefix works; the suffix only needs to be stable
# across restarts so the Director's cached identity stays valid.
mkdir -p "$BASE/server/state"
SA_TOKEN_FILE="$BASE/server/state/sa-token"
if [ ! -f "$SA_TOKEN_FILE" ]; then
    { printf 'ServerId='; head -c 32 /dev/urandom | base64 -w0; } > "$SA_TOKEN_FILE"
fi
export AMP_TOKEN="$(cat "$SA_TOKEN_FILE")"

echo "[entrypoint] [INFO] Dune Awakening — Pelican boot sequence starting"
echo "[entrypoint] [INFO]   BASE=$BASE"
echo "[entrypoint] [INFO]   World title: ${DUNE_WORLD_TITLE:-<unset>}"
echo "[entrypoint] [INFO]   Region:      ${DUNE_REGION:-<unset>}"
echo "[entrypoint] [INFO]   External IP: ${DUNE_EXTERNAL_IP:-<unset>}"

# Consume a pending world-reset / world-rollback marker BEFORE prestart:
# prestart initdb's + loads the schema whenever server/state/pg is fresh,
# so the reset is a datadir set-aside and the ordinary first-boot path
# builds the new empty world. No marker → no-op; any doubt → boots the
# old world untouched. See scripts/admin_worldreset.py.
run_boot_stage scripts/apply-world-reset.sh "$BASE"

# Optional boot-time game update. This fork enables it by default via the
# DUNE_AUTO_UPDATE egg variable; set that variable to 0 to restore the
# upstream Reinstall-only behaviour. Runs before prestart and before any game
# service exists, so binaries are never swapped under live players.
run_boot_stage scripts/update-game.sh "$BASE"

run_boot_stage scripts/prestart.sh "$BASE"

# Apply panel-driven overrides to Funcom's UE5 ini files after prestart
# seeds the templates. Every boot rewrites whatever the operator changed
# in the panel; empty/unset env vars are skipped so manual edits survive.
# Full mapping (env → file/section/key) lives in scripts/apply-config.sh.
run_boot_stage scripts/apply-config.sh "$BASE"

# Inject dimensional partitions into world-template.yaml so the
# BattleGroup CR mock-k8s exposes to Director includes them. Must come
# before start-mock-k8s.sh because mock-k8s reads the YAML once at boot.
run_boot_stage scripts/patch-world-template.sh "$BASE"

# Register event maps the game ships but Funcom's template leaves out (the
# Halloween 2026 wreck, Blood and Ice's Polar Cap and The Facility): without a template entry the Director binds no travel
# queue for them and the client hangs on "Connecting". Same reason to run
# before mock-k8s. Never blocks the boot: on an unrecognised template it
# leaves the file alone and only those maps stay unreachable.
python3 "$BASE/scripts/patch_event_maps.py" "$BASE/server/scripts/setup/templates/world-template.yaml" \
  || warn "patch_event_maps failed: maps missing from the template (Halloween wreck, Polar Cap, The Facility) stay unreachable this boot"

run_boot_stage scripts/start-pg.sh "$BASE"
run_boot_stage scripts/migrate-db.sh "$BASE"
# Re-apply the BaseBackup wipe-guard AFTER migrations (they can replace the
# guarded Funcom function). No-op while base-guard.json enabled:false, and
# never blocks the boot. See scripts/admin_baseguard.py.
run_boot_stage scripts/apply-base-guard.sh "$BASE"
run_boot_stage scripts/start-mq-admin.sh "$BASE"
run_boot_stage scripts/start-mq-game.sh "$BASE"
run_boot_stage scripts/start-text-router.sh "$BASE"
# fls-stub must come before mock-k8s — mock-k8s pre-spawns AlwaysWarmMaps
# (Survival_1, Overmap, DeepDesert_1) immediately at startup, and those
# UE5 instances call FLS Battlegroups_IsPlayerAuthorized on first travel
# attempt. If the stub isn't listening yet they fall back to real FLS,
# which returns 500 "Invalid JSON" for self-hosted JWTs and blocks travel.
run_boot_stage scripts/start-fls-stub.sh "$BASE"
run_boot_stage scripts/start-mock-k8s.sh "$BASE"
run_boot_stage scripts/start-director.sh "$BASE"
run_boot_stage scripts/start-gateway.sh "$BASE"
run_boot_stage scripts/start-admin-http.sh "$BASE"
# Welcome-kit scanner (Phase 6). No-op while welcome-kit.json enabled:false, so
# always safe to launch; grants run only after an operator enables a package.
run_boot_stage scripts/start-welcome-scanner.sh "$BASE"
# Unattended scheduler (auto-restart + auto-backup). No-op while both tasks are
# disabled in data/admin/schedule.json, so always safe to launch.
run_boot_stage scripts/start-scheduler.sh "$BASE"
# Market-bot autonomous loop (7b-3). No-op while market-bot.json enabled:false,
# so always safe to launch; tops up listings + gamble-buys only once armed.
run_boot_stage scripts/start-market-bot.sh "$BASE"
# Player chat commands (!ping/!kit — DST v13.4 port). No-op while
# chat-commands.json enabled:false (a disabled tick also drops the chat
# copy-queue), so always safe to launch.
run_boot_stage scripts/start-chat-commands.sh "$BASE"
# Demand-based autoscaler. No-op while autoscaler.json enabled:false, so always
# safe to launch; drains idle on-demand maps + wakes/load-scales them once armed.
run_boot_stage scripts/start-autoscaler.sh "$BASE"
# Player-events + battlepass engines (dune-admin port). No-op while both
# events-engine.json and battlepass.json say enabled:false, so always safe
# to launch; zone races/milestones and the intel pass run only once armed.
run_boot_stage scripts/start-player-events.sh "$BASE"

# Is this server still on the build Steam publishes? The depot is downloaded
# at install time only, so a deployment silently stays on the build it was
# installed with; the first symptom is players hitting "M52 Outdated Client",
# which names the client and not the server that is actually behind.
# Backgrounded and advisory: one short HTTP lookup, nothing here blocks the
# boot, a failed lookup prints nothing, and DUNE_BUILD_CHECK_URL=off disables
# it outright.
bash scripts/check-game-build.sh "$BASE" &

# Spawn dimensional UE5 partitions for cross-Sietch travel destinations.
# prestart.sh has already seeded the dim>0 world_partition rows; this
# script materializes each as a UE5 process and wires server_id back to
# the row. Backgrounded because the warm partitions are already up by
# now, and the dimensional ones can finish booting while console.sh
# starts watching logs. Combined with IGNORE_IGWO_API_SERVER_CHECK on
# Director (start-director.sh), Sandstorm travel to DD / Arrakeen /
# HarkoVillage allocates correctly instead of returning Code 17
# (TravelResponseCode.DestinationTemporarilyUnavailable). See
# wiki/syntheses/dune-director-ignore-igwo-fix-2026-05-29.md.
bash scripts/start-ue5-dimensions.sh "$BASE" &

exec bash scripts/console.sh "$BASE"
