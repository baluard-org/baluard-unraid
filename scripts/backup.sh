#!/usr/bin/env bash
# baluard-unraid backup job. Invoked by cron with a schedule tag
# (daily | weekly | monthly | custom), or "all" for run-on-start/manual runs.
# Per-vault config: one .env drop-in per vault in /config/vaults.d/.
set -euo pipefail

TAG="${1:-}"
VAULTS_DIR=/config/vaults.d
BACKUP_ROOT=/backups
PUID="${PUID:-99}"
PGID="${PGID:-100}"
BALUARD_SCHEDULE="${BALUARD_SCHEDULE:-daily}"
BALUARD_RETENTION="${BALUARD_RETENTION:-5}"
BALUARD_AUTO_UPDATE="${BALUARD_AUTO_UPDATE:-true}"
BALUARD_WEBHOOK_URL="${BALUARD_WEBHOOK_URL:-}"

log() { echo "[backup $(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# In-place CLI update from official GitHub releases (0.9.5 ships no
# 'baluard update' subcommand). Checksum-verified like the image build;
# any failure keeps the installed version. The daemon supervisor loop in
# the entrypoint restarts the killed daemon on the new binary.
self_update() {
  local current latest asset url
  current="$(cat /usr/local/bin/.baluard-version 2>/dev/null || echo unknown)"
  latest="$(curl -fsSL -m 20 https://api.github.com/repos/baluard-org/baluard/releases/latest 2>/dev/null \
    | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4)"
  [ -n "$latest" ] || { log "update: could not read latest release; keeping $current"; return 0; }
  [ "$latest" = "$current" ] && return 0
  log "update: baluard $current -> $latest"
  url="https://github.com/baluard-org/baluard/releases/download/$latest"
  asset=Baluard-cli-amd64.tar.gz
  curl -fsSL -m 120 -o "/tmp/$asset" "$url/$asset" || { log "update: download failed; keeping $current"; return 0; }
  curl -fsSL -m 20 -o /tmp/SHA256SUMS "$url/SHA256SUMS" || { log "update: sums download failed; keeping $current"; return 0; }
  grep -F "$asset" /tmp/SHA256SUMS | (cd /tmp && sha256sum -c -) || { log "update: checksum failed; keeping $current"; return 0; }
  tar -xzf "/tmp/$asset" -C /usr/local/bin
  chmod 755 /usr/local/bin/baluard /usr/local/bin/baluard-daemon
  echo "$latest" > /usr/local/bin/.baluard-version
  rm -f "/tmp/$asset" /tmp/SHA256SUMS
  pkill -f baluard-daemon || true
  log "update: installed $latest"
}

# Root does the binary update (it owns /usr/local/bin), then drops to the
# appuser for everything else so backup files carry the Unraid share owner.
if [ "$(id -u)" = "0" ]; then
  if [ "$BALUARD_AUTO_UPDATE" = "true" ]; then
    self_update
  fi
  exec gosu "$PUID:$PGID" env \
    TAG="$TAG" BALUARD_SCHEDULE="$BALUARD_SCHEDULE" BALUARD_RETENTION="$BALUARD_RETENTION" \
    BALUARD_AUTO_UPDATE="$BALUARD_AUTO_UPDATE" BALUARD_WEBHOOK_URL="$BALUARD_WEBHOOK_URL" \
    BALUARD_GIT_TOKEN="${BALUARD_GIT_TOKEN:-}" BALUARD_BACKUP_PASSPHRASE="${BALUARD_BACKUP_PASSPHRASE:-}" \
    BALUARD_DATA_DIR="$BALUARD_DATA_DIR" BALUARD_SOCKET="$BALUARD_SOCKET" BALUARD_LOG_DIR="$BALUARD_LOG_DIR" \
    HOME=/config "$0" "$@"
fi

[ -n "$TAG" ] || { log "FATAL: schedule tag argument required"; exit 2; }

notify() { # $1=slug $2=status
  [ -n "$BALUARD_WEBHOOK_URL" ] || return 0
  curl -fsS -m 10 -H 'Content-Type: application/json' \
    -d "{\"vault\":\"$1\",\"status\":\"$2\",\"time\":\"$(date -Iseconds)\"}" \
    "$BALUARD_WEBHOOK_URL" >/dev/null || true
}

# Unlock with the master password; a fresh clone has no device key, so the
# first unlock needs a one-time recovery-phrase enrollment.
unlock_vault() { # $1=daemon_slug $2=master_password
  if BALUARD_PASSWORD="$2" baluard --vault "$1" unlock; then return 0; fi
  if [ -n "${VAULT_RECOVERY_PHRASE:-}" ]; then
    log "[$1] no device key; enrolling with recovery phrase (one-time)"
    BALUARD_RECOVERY_PHRASE="$VAULT_RECOVERY_PHRASE" BALUARD_PASSWORD="$2" \
      baluard --vault "$1" device enroll-with-phrase --yes || return 1
    BALUARD_PASSWORD="$2" baluard --vault "$1" unlock
  else
    log "[$1] unlock failed; on a fresh clone set VAULT_RECOVERY_PHRASE once"
    return 1
  fi
}

# Keep only the newest N job-produced files in a vault's backup dir.
# Deletion is anchored to the exact "<slug>-<timestamp>.<ext>" naming this
# script creates; nothing else on the share is ever touched.
prune() { # $1=dir $2=slug $3=ext $4=keep
  local keep="$4"
  [ "$keep" -gt 0 ] 2>/dev/null || return 0
  local pattern="$2-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].$3"
  find "$1" -maxdepth 1 -name "$pattern" -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | cut -d' ' -f2- | tail -n +$((keep + 1)) | while read -r f; do
      rm -f "$f"
    done
}

# Drop-in values are DATA, never code: parse KEY=VALUE lines without eval
# or source, so an unquoted recovery phrase or a hostile line cannot execute.
# Only whitelisted keys are exported; unknown keys are ignored with a note.
load_dropin() { # $1=drop-in file
  local line key val known
  known=" VAULT_URL VAULT_FOLDER VAULT_SLUG VAULT_FORMAT VAULT_PASSWORD VAULT_RECOVERY_PHRASE VAULT_BACKUP_PASSPHRASE VAULT_RETENTION VAULT_SCHEDULE VAULT_GIT_TOKEN "
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) log "config: ignoring malformed line (no =): ${line%% *}"; continue ;; esac
    key="${line%%=*}"
    key="${key#"${key%%[![:space:]]*}"}"   # ltrim
    val="${line#*=}"
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    case "$known" in *" $key "*) ;; *) log "config: ignoring unknown key: $key"; continue ;; esac
    export "$key=$val"
  done < "$1"
}

backup_one() { # $1=drop-in file; called inside a per-vault subshell
  unset VAULT_URL VAULT_FOLDER VAULT_SLUG VAULT_FORMAT VAULT_PASSWORD \
    VAULT_RECOVERY_PHRASE VAULT_BACKUP_PASSPHRASE VAULT_RETENTION \
    VAULT_SCHEDULE VAULT_GIT_TOKEN
  load_dropin "$1"

  if [ -z "${VAULT_URL:-}" ] && [ -z "${VAULT_FOLDER:-}" ]; then
    echo "skip: neither VAULT_URL nor VAULT_FOLDER set"
    return 0
  fi

  # The daemon registers a clone under the repo name (0.9.5 ignores
  # --slug overrides), so the daemon slug is always URL-derived;
  # VAULT_SLUG names only the backup folder on the share.
  local daemon_slug
  daemon_slug="$(basename "$VAULT_URL")"
  daemon_slug="${daemon_slug%.git}"
  local slug="${VAULT_SLUG:-$daemon_slug}"

  local sched="${VAULT_SCHEDULE:-}"
  if [ "$TAG" != "all" ]; then
    if [ -n "$sched" ]; then
      [ "$sched" = "$TAG" ] || return 0
    else
      [ "$TAG" = "$BALUARD_SCHEDULE" ] || return 0
    fi
  fi

  local format="${VAULT_FORMAT:-zip}"
  local keep="${VAULT_RETENTION:-$BALUARD_RETENTION}"

  if [ "$format" = "mirror" ]; then
    # Read-only git mirror of the vault repo: encrypted content plus full
    # history with no vault membership, no enrollment and no master
    # password. For vaults this box has not joined as a device (the CLI's
    # clone-url enrolls at clone time, which an uninvited device cannot do).
    local mdir="$BALUARD_DATA_DIR/mirrors/$slug.git" ask=""
    mkdir -p "$BALUARD_DATA_DIR/mirrors" "$BACKUP_ROOT/$slug"
    local tok="${VAULT_GIT_TOKEN:-${BALUARD_GIT_TOKEN:-}}"
    case "$VAULT_URL" in
      ssh://*|git@*)
        export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=yes"
        ;;
      https://*)
        if [ -z "$tok" ]; then
          log "[$slug] FATAL: https mirror needs VAULT_GIT_TOKEN (or BALUARD_GIT_TOKEN)"
          return 1
        fi
        local ask="$BALUARD_DATA_DIR/mirrors/.askpass.$$"
        cat > "$ask" <<'ASKPASS'
#!/bin/sh
case "$1" in *User*) echo x-access-token;; *) printf '%s' "$GIT_ASKPASS_TOKEN";; esac
ASKPASS
        chmod 700 "$ask"
        export GIT_ASKPASS="$ask" GIT_ASKPASS_TOKEN="$tok"
        ;;
      *)
        log "[$slug] FATAL: mirror needs an https:// or ssh:// VAULT_URL (got: $VAULT_URL)"
        return 1
        ;;
    esac
    if [ -d "$mdir" ]; then
      git --git-dir "$mdir" fetch --all --prune >/dev/null 2>&1 || { log "[$slug] FATAL: mirror fetch failed"; rm -f "$ask" 2>/dev/null; unset GIT_SSH_COMMAND GIT_ASKPASS tok; return 1; }
    else
      git clone --mirror --quiet "$VAULT_URL" "$mdir" || { log "[$slug] FATAL: mirror clone failed (check key/token and pinned known_hosts)"; rm -f "$ask" 2>/dev/null; unset GIT_SSH_COMMAND GIT_ASKPASS tok; return 1; }
    fi
    rm -f "$ask"
    unset GIT_SSH_COMMAND GIT_ASKPASS tok
    local mstamp mout
    mstamp="$(date '+%Y%m%d-%H%M%S')"
    mout="$BACKUP_ROOT/$slug/$slug-$mstamp.zip"
    (cd "$mdir" && zip -qr "$mout" .) || { log "[$slug] FATAL: zip failed"; return 1; }
    unzip -tqq "$mout" >/dev/null || { log "[$slug] FATAL: zip integrity check failed"; return 1; }
    if [ ! -s "$mout" ]; then
      log "[$slug] FATAL: backup produced no output"
      return 1
    fi
    prune "$BACKUP_ROOT/$slug" "$slug" zip "$keep"
    log "[$slug] done: $mout ($(stat -c %s "$mout" | numfmt --to=iec))"
    return 0
  fi

  if [ -n "${VAULT_FOLDER:-}" ]; then
    # Folder-sync vaults: the bare repo in the folder IS the vault. The
    # released CLI refuses file:// remotes by design, so there is no clone
    # or unlock; a bare repo archive carries the full history and is
    # restorable by re-associating the folder. Entry exports are not
    # possible without a working clone.
    if [ "$format" != "zip" ]; then
      log "[$slug] FATAL: folder vaults support VAULT_FORMAT=zip only (got: $format)"
      return 1
    fi
    mkdir -p "$BACKUP_ROOT/$slug"
    local fstamp fout
    fstamp="$(date '+%Y%m%d-%H%M%S')"
    fout="$BACKUP_ROOT/$slug/$slug-$fstamp.zip"
    (cd "$VAULT_FOLDER" && zip -qr "$fout" .) || { log "[$slug] FATAL: zip failed"; return 1; }
    unzip -tqq "$fout" >/dev/null || { log "[$slug] FATAL: zip integrity check failed"; return 1; }
    if [ ! -s "$fout" ]; then
      log "[$slug] FATAL: backup produced no output"
      return 1
    fi
    prune "$BACKUP_ROOT/$slug" "$slug" zip "$keep"
    log "[$slug] done: $fout ($(stat -c %s "$fout" | numfmt --to=iec))"
    return 0
  fi

  # https clone auth: per-vault token wins over the container-wide one.
  if [ -n "${VAULT_GIT_TOKEN:-}" ]; then export BALUARD_GIT_TOKEN="$VAULT_GIT_TOKEN"; fi
  # ssh clone auth: keys come from the ssh-agent started by the entrypoint
  # (libgit2 only does agent auth); drop key files into /config/ssh/*.key.

  if [ ! -d "$BALUARD_DATA_DIR/vaults/$daemon_slug" ]; then
    log "[$slug] first run: cloning from remote"
    baluard sync clone-url "$VAULT_URL" || { log "[$slug] FATAL: clone failed"; return 1; }
  else
    log "[$slug] pulling latest"
    baluard --vault "$daemon_slug" sync pull || { log "[$slug] FATAL: pull failed"; return 1; }
  fi

  mkdir -p "$BACKUP_ROOT/$slug"
  local stamp out
  stamp="$(date '+%Y%m%d-%H%M%S')"

  case "$format" in
    zip)
      out="$BACKUP_ROOT/$slug/$slug-$stamp.zip"
      (cd "$BALUARD_DATA_DIR/vaults/$daemon_slug" && zip -qr "$out" .) || { log "[$slug] FATAL: zip failed"; return 1; }
      unzip -tqq "$out" >/dev/null || { log "[$slug] FATAL: zip integrity check failed"; return 1; }
      ;;
    bldbak)
      [ -n "${VAULT_PASSWORD:-}" ] || { log "[$slug] FATAL: format=bldbak needs VAULT_PASSWORD"; return 1; }
      local pass="${VAULT_BACKUP_PASSPHRASE:-${BALUARD_BACKUP_PASSPHRASE:-}}"
      [ -n "$pass" ] || { log "[$slug] FATAL: format=bldbak needs VAULT_BACKUP_PASSPHRASE (or BALUARD_BACKUP_PASSPHRASE)"; return 1; }
      out="$BACKUP_ROOT/$slug/$slug-$stamp.bldbak"
      unlock_vault "$daemon_slug" "$VAULT_PASSWORD" || { log "[$slug] FATAL: unlock failed"; return 1; }
      BALUARD_BACKUP_PASSPHRASE="$pass" baluard --vault "$daemon_slug" export --encrypted "$out" --force || { log "[$slug] FATAL: export failed"; baluard --vault "$daemon_slug" lock || true; return 1; }
      baluard --vault "$daemon_slug" lock || true
      unset VAULT_PASSWORD VAULT_RECOVERY_PHRASE pass
      ;;
    json)
      [ -n "${VAULT_PASSWORD:-}" ] || { log "[$slug] FATAL: format=json needs VAULT_PASSWORD"; return 1; }
      out="$BACKUP_ROOT/$slug/$slug-$stamp.json"
      unlock_vault "$daemon_slug" "$VAULT_PASSWORD" || { log "[$slug] FATAL: unlock failed"; return 1; }
      baluard --vault "$daemon_slug" export --format baluard "$out" --force || { log "[$slug] FATAL: export failed"; baluard --vault "$daemon_slug" lock || true; return 1; }
      baluard --vault "$daemon_slug" lock || true
      unset VAULT_PASSWORD VAULT_RECOVERY_PHRASE
      ;;
    *)
      log "[$slug] FATAL: VAULT_FORMAT must be zip, mirror, bldbak, or json (got: $format)"
      return 1
      ;;
  esac

  if [ ! -s "$out" ]; then
    log "[$slug] FATAL: backup produced no output"
    return 1
  fi

  prune "$BACKUP_ROOT/$slug" "$slug" "${out##*.}" "$keep"
  log "[$slug] done: $out ($(stat -c %s "$out" | numfmt --to=iec))"
}

# ── main ──
mkdir -p "$BACKUP_ROOT"
shopt -s nullglob
files=("$VAULTS_DIR"/*.env)
shopt -u nullglob

if [ "${#files[@]}" -eq 0 ]; then
  log "no vault drop-ins in $VAULTS_DIR; nothing to do"
  exit 0
fi

fail=0
for f in "${files[@]}"; do
  name="$(basename "$f")"
  log "== $name (tag: $TAG)"
  # Per-vault subshell: one drop-in's variables or failure never leak into
  # the next vault's pass.
  if ! ( backup_one "$f" ); then
    log "[$name] FAILED"
    notify "$name" failed
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  log "one or more vaults failed"
  exit 1
fi
log "all vaults ok"
