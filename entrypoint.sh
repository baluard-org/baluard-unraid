#!/usr/bin/env bash
# baluard-unraid container entrypoint.
# Prepares the appuser, starts the baluard daemon, writes the cron schedule
# from BALUARD_SCHEDULE plus any per-vault VAULT_SCHEDULE overrides, then
# keeps cron in the foreground. tini is PID 1.
set -euo pipefail

PUID="${PUID:-99}"
PGID="${PGID:-100}"
TZ="${TZ:-Etc/UTC}"
BALUARD_SCHEDULE="${BALUARD_SCHEDULE:-daily}"
BALUARD_CRON="${BALUARD_CRON:-}"
BALUARD_RUN_ON_START="${BALUARD_RUN_ON_START:-false}"
VAULTS_DIR=/config/vaults.d

log() { echo "[baluard-unraid] $*"; }
die() { echo "[baluard-unraid] FATAL: $*" >&2; exit 1; }

# Map a schedule preset to a cron expression. Prints nothing for "custom".
schedule_expr() {
  case "$1" in
    daily)   echo "0 3 * * *" ;;
    weekly)  echo "0 3 * * 0" ;;
    monthly) echo "0 3 1 * *" ;;
    *)       return 1 ;;
  esac
}

resolve_expr() {
  local tag="$1"
  if [ "$tag" = "custom" ]; then
    [ -n "$BALUARD_CRON" ] || die "BALUARD_SCHEDULE=custom requires BALUARD_CRON (a cron expression)"
    # shellcheck disable=SC2086  # word count is the point
    set -- $BALUARD_CRON
    [ "$#" -ge 5 ] || die "BALUARD_CRON needs at least 5 fields (got: $BALUARD_CRON)"
    echo "$BALUARD_CRON"
  else
    schedule_expr "$tag" || die "BALUARD_SCHEDULE must be daily, weekly, monthly, or custom (got: $tag)"
  fi
}

# ── appuser (numeric id match for Unraid share perms) ──
[ "$PUID" != "0" ] || die "PUID=0 would run backups as root; refusing"
getent group "$PGID" >/dev/null || groupadd -o -g "$PGID" baluard
getent passwd "$PUID" >/dev/null || useradd -o -u "$PUID" -g "$PGID" -d /config -s /usr/sbin/nologin baluard

# ── dirs ──
mkdir -p /config/data /config/logs /config/run /config/ssh /config/.ssh "$VAULTS_DIR"
chown -R "$PUID:$PGID" /config
chown "$PUID:$PGID" /backups
chmod 700 /config/ssh /config/.ssh

# The daemon resolves ssh host keys against $HOME/.ssh/known_hosts; keep
# every process on the same HOME so the fail-closed check finds the seed.
export HOME=/config

# ── timezone (cron + backup filenames both read the system zone) ──
if [ -e "/usr/share/zoneinfo/$TZ" ]; then
  ln -fs "/usr/share/zoneinfo/$TZ" /etc/localtime
  dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true
else
  log "TZ '$TZ' unknown; keeping UTC"
fi

if [ -z "$(ls -A "$VAULTS_DIR"/*.env 2>/dev/null)" ]; then
  log "No vault drop-ins in $VAULTS_DIR yet. Add one .env file per vault (see config/vaults.d.example)."
  log "The container stays up; backup runs will no-op until a drop-in appears."
fi

# ── ssh agent for the daemon (libgit2 ssh clones only do agent auth) ──
SSH_AUTH_SOCK=/config/run/ssh-agent.sock
export SSH_AUTH_SOCK
rm -f "$SSH_AUTH_SOCK"
gosu "$PUID:$PGID" ssh-agent -a "$SSH_AUTH_SOCK" >/dev/null
for key in /config/ssh/*.key; do
  [ -e "$key" ] || continue
  chown "$PUID:$PGID" "$key"
  chmod 600 "$key"
  if err="$(gosu "$PUID:$PGID" ssh-add "$key" 2>&1)"; then
    log "ssh key loaded: $(basename "$key")"
  else
    log "ssh key NOT loaded: $(basename "$key") ($err)"
  fi
done

# ── baluard daemon, supervised, as appuser ──
daemon_loop() {
  while true; do
    gosu "$PUID:$PGID" baluard-daemon </dev/null
    log "daemon exited; restarting in 2s"
    sleep 2
  done
}
daemon_loop &
DAEMON_LOOP_PID=$!

for _ in $(seq 1 30); do
  if gosu "$PUID:$PGID" baluard ping >/dev/null 2>&1; then break; fi
  sleep 1
done
gosu "$PUID:$PGID" baluard ping >/dev/null 2>&1 \
  || die "baluard daemon did not become ready; check /config/logs"

log "daemon ready (socket: ${BALUARD_SOCKET:-default})"

# ── cron: one line per distinct schedule (global + per-vault overrides) ──
# Debian cron passes almost no environment to jobs (no PATH to
# /usr/local/bin, no BALUARD_*, no SSH_AUTH_SOCK), so the job sources a
# generated env file first. Same trust level as the vaults.d drop-ins:
# it can hold the git token and backup passphrase, so it stays root-owned
# mode 600 next to them.
ENV_FILE=/config/run/cron-env.sh
umask 077
{
  echo "export PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'"
  echo "export HOME='$HOME'"
  echo "export SSH_AUTH_SOCK='$SSH_AUTH_SOCK'"
  echo "export PUID='$PUID' PGID='$PGID' TZ='$TZ'"
  echo "export BALUARD_DATA_DIR='${BALUARD_DATA_DIR}' BALUARD_SOCKET='${BALUARD_SOCKET}' BALUARD_LOG_DIR='${BALUARD_LOG_DIR}'"
  echo "export BALUARD_SCHEDULE='${BALUARD_SCHEDULE}' BALUARD_RETENTION='${BALUARD_RETENTION}' BALUARD_AUTO_UPDATE='${BALUARD_AUTO_UPDATE}'"
  echo "export BALUARD_CRON='${BALUARD_CRON:-}'"
  q() { printf "export %s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")"; }
  [ -z "${BALUARD_GIT_TOKEN:-}" ] || q BALUARD_GIT_TOKEN "$BALUARD_GIT_TOKEN"
  [ -z "${BALUARD_BACKUP_PASSPHRASE:-}" ] || q BALUARD_BACKUP_PASSPHRASE "$BALUARD_BACKUP_PASSPHRASE"
  [ -z "${BALUARD_WEBHOOK_URL:-}" ] || q BALUARD_WEBHOOK_URL "$BALUARD_WEBHOOK_URL"
} > "$ENV_FILE"

valid_tag() { case "$1" in daily|weekly|monthly|custom) return 0 ;; *) return 1 ;; esac }

extra="$(for f in "$VAULTS_DIR"/*.env; do
  [ -e "$f" ] || continue
  t="$(sed -n 's/^[[:space:]]*VAULT_SCHEDULE=//p' "$f" | head -1)"
  t="${t%\"}"; t="${t#\"}"; t="${t%\'}"; t="${t#\'}"
  t="$(printf '%s' "$t" | tr -d '[:space:]')"
  [ -n "$t" ] || continue
  if valid_tag "$t"; then printf '%s\n' "$t"; else log "note: $(basename "$f") has invalid VAULT_SCHEDULE '$t'; skipping it"; fi
done | sort -u)"
valid_tag "$BALUARD_SCHEDULE" || die "BALUARD_SCHEDULE must be daily, weekly, monthly, or custom (got: $BALUARD_SCHEDULE)"
tags="$(printf '%s\n%s\n' "$BALUARD_SCHEDULE" "$extra" | sort -u)"

CRON_FILE=/etc/cron.d/baluard-unraid
: > "$CRON_FILE"
echo '# Generated by the container entrypoint. Do not edit; schedules come from env + vaults.d.' >> "$CRON_FILE"
# Schedule tags are single words, so word splitting is the iteration here.
for t in $tags; do
  expr="$(resolve_expr "$t")"
  # Source the env file, then send all job output to PID 1's stdout/stderr
  # (docker logs); the container has no MTA, so unsent cron mail is lost.
  echo "$expr root . $ENV_FILE && exec /scripts/backup.sh $t >>/proc/1/fd/1 2>>/proc/1/fd/2" >> "$CRON_FILE"
  log "schedule: $t ($expr)"
done
chmod 644 "$CRON_FILE"
umask 022

if [ "$BALUARD_RUN_ON_START" = "true" ]; then
  log "BALUARD_RUN_ON_START=true; running a full backup pass now"
  /scripts/backup.sh all &
fi

cron -f &
CRON_PID=$!

cleanup() {
  kill "$CRON_PID" "$DAEMON_LOOP_PID" 2>/dev/null || true
  pkill -f baluard-daemon 2>/dev/null || true
}
trap cleanup TERM INT
wait "$CRON_PID"
