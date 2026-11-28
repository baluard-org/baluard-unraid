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
  local current latest asset url tmp was_up
  current="$(cat /usr/local/bin/.baluard-version 2>/dev/null || echo unknown)"
  # Assignment must not die under set -e/pipefail: update failures fall
  # back to the installed version, by design.
  latest="$(curl -fsSL -m 20 https://api.github.com/repos/baluard-org/baluard/releases/latest 2>/dev/null \
    | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4)" || latest=""
  case "$latest" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *)
      if [ -z "$latest" ]; then
        log "update: could not read latest release; keeping $current"
      else
        log "update: refusing non-semver tag '$latest'; keeping $current"
      fi
      return 0
      ;;
  esac
  if [ "$latest" = "$current" ]; then return 0; fi
  log "update: baluard $current -> $latest"
  url="https://github.com/baluard-org/baluard/releases/download/$latest"
  asset=Baluard-cli-amd64.tar.gz
  tmp="$(mktemp -d)" || { log "update: no tmpdir; keeping $current"; return 0; }
  curl -fsSL -m 120 -o "$tmp/$asset" "$url/$asset" || { log "update: download failed; keeping $current"; rm -rf "$tmp"; return 0; }
  curl -fsSL -m 20 -o "$tmp/SHA256SUMS" "$url/SHA256SUMS" || { log "update: sums download failed; keeping $current"; rm -rf "$tmp"; return 0; }
  # Anchor on the exact filename (end of line); a loose substring would
  # also match a .sig line for the same asset.
  grep -E " ${asset}\$" "$tmp/SHA256SUMS" | (cd "$tmp" && sha256sum -c -) || { log "update: checksum failed; keeping $current"; rm -rf "$tmp"; return 0; }
  # Verify before anything touches the live binaries, then swap atomically.
  tar -xzf "$tmp/$asset" -C "$tmp" || { log "update: extract failed; keeping $current"; rm -rf "$tmp"; return 0; }
  "$tmp/baluard" --version >/dev/null 2>&1 || { log "update: new binary failed smoke test; keeping $current"; rm -rf "$tmp"; return 0; }
  cp -f /usr/local/bin/baluard /usr/local/bin/.baluard.prev 2>/dev/null || true
  cp -f /usr/local/bin/baluard-daemon /usr/local/bin/.baluard-daemon.prev 2>/dev/null || true
  mv -f "$tmp/baluard" "$tmp/baluard-daemon" /usr/local/bin/
  chmod 755 /usr/local/bin/baluard /usr/local/bin/baluard-daemon
  echo "$latest" > /usr/local/bin/.baluard-version
  rm -rf "$tmp"
  # Hand the daemon to the entrypoint supervisor on the new binary, and
  # wait for it to be back before vault jobs run against it.
  was_up=0
  if baluard ping >/dev/null 2>&1; then was_up=1; fi
  pkill -f baluard-daemon || true
  if [ "$was_up" = 1 ]; then
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      if baluard ping >/dev/null 2>&1; then break; fi
      if [ "$i" = 15 ]; then log "update: daemon not back after restart; entrypoint keeps supervising"; fi
      sleep 1
    done
  fi
  log "update: installed $latest"
}

# Root does the binary update (it owns /usr/local/bin), then drops to the
# appuser for everything else so backup files carry the Unraid share owner.
# gosu inherits the environment, so no secrets on the command line.
if [ "$(id -u)" = "0" ]; then
  if [ "${BALUARD_REEXEC:-}" = "1" ]; then
    log "FATAL: re-exec as root again; refusing (PUID must not be 0)"
    exit 2
  fi
  if [ "$BALUARD_AUTO_UPDATE" = "true" ]; then
    self_update
  fi
  export HOME=/config BALUARD_REEXEC=1
  exec gosu "$PUID:$PGID" "$0" "$@"
fi

[ -n "$TAG" ] || { log "FATAL: schedule tag argument required"; exit 2; }

notify() { # $1=slug $2=status
  [ -n "${BALUARD_WEBHOOK_URL:-}" ] || return 0
  # text/content together: Discord wants content, Slack wants text. The
  # slug comes from a drop-in filename, so it is stripped to safe JSON
  # characters instead of escaped properly (no jq in the image).
  local safe_slug safe_status
  safe_slug="$(printf '%s' "$1" | tr -cd '[:alnum:]_.-')"
  safe_status="$(printf '%s' "$2" | tr -cd '[:alnum:]_.-')"
  if ! curl -fsS -m 10 -H 'Content-Type: application/json' \
    -d "{\"text\":\"baluard-unraid: ${safe_slug} ${safe_status}\",\"content\":\"baluard-unraid: ${safe_slug} ${safe_status}\",\"vault\":\"${safe_slug}\",\"status\":\"${safe_status}\",\"time\":\"$(date -Iseconds)\"}" \
    "${BALUARD_WEBHOOK_URL}" >/dev/null; then
    log "webhook: notification failed (non-fatal)"
  fi
  return 0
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
  # Sort by filename, not mtime: the timestamp is in the name, so name
  # order is chronological, while mtimes move on rsync/restore touches.
  local pattern="$2-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].$3"
  find "$1" -maxdepth 1 -name "$pattern" -printf '%f\n' 2>/dev/null \
    | LC_ALL=C sort -r | tail -n +$((keep + 1)) | while read -r f; do
      rm -f "$1/$f"
    done
}

# Drop-in values are DATA, never code: parse KEY=VALUE lines without eval
# or source, so an unquoted recovery phrase or a hostile line cannot execute.
# Only whitelisted keys are exported; unknown keys are ignored with a note.
load_dropin() { # $1=drop-in file
  local line key val known lineno=0
  known=" VAULT_URL VAULT_FOLDER VAULT_SLUG VAULT_FORMAT VAULT_PASSWORD VAULT_RECOVERY_PHRASE VAULT_BACKUP_PASSPHRASE VAULT_RETENTION VAULT_SCHEDULE VAULT_GIT_TOKEN VAULT_SSH_KEY "
  # The || [ -n ] keeps a final line that lacks a trailing newline (SMB
  # and Notepad edits do that). \r is stripped for CRLF drop-ins.
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) log "config: ignoring malformed line $lineno (no =)"; continue ;; esac
    key="${line%%=*}"
    key="${key#"${key%%[![:space:]]*}"}"   # ltrim
    val="${line#*=}"
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    case "$known" in *" $key "*) ;; *) log "config: ignoring unknown key '$key' (line $lineno)"; continue ;; esac
    export "$key=$val"
  done < "$1"
}

backup_one() { # $1=drop-in file; called inside a per-vault subshell
  unset VAULT_URL VAULT_FOLDER VAULT_SLUG VAULT_FORMAT VAULT_PASSWORD \
    VAULT_RECOVERY_PHRASE VAULT_BACKUP_PASSPHRASE VAULT_RETENTION \
    VAULT_SCHEDULE VAULT_GIT_TOKEN VAULT_SSH_KEY
  load_dropin "$1"

  if [ -z "${VAULT_URL:-}" ] && [ -z "${VAULT_FOLDER:-}" ]; then
    log "[$(basename "$1")] FATAL: neither VAULT_URL nor VAULT_FOLDER set"
    return 1
  fi

  # CLI-managed vaults (zip/bldbak/json) register their clone under the
  # repo name (0.9.5 ignores --slug overrides), so the daemon slug is
  # always URL-derived; VAULT_SLUG names only the backup folder on the
  # share. Mirror vaults never talk to the daemon at all.
  local daemon_slug=""
  if [ -n "${VAULT_URL:-}" ]; then
    daemon_slug="$(basename "$VAULT_URL")"
    daemon_slug="${daemon_slug%.git}"
  fi
  local slug="${VAULT_SLUG:-${daemon_slug:-$(basename "${VAULT_FOLDER%/}")}}"
  slug="${slug%.git}"
  case "$slug" in
    [A-Za-z0-9][A-Za-z0-9._-]*) ;;
    *) log "FATAL: unsafe backup folder name '$slug' (set VAULT_SLUG)"; return 1 ;;
  esac

  local sched="${VAULT_SCHEDULE:-}"
  if [ "$TAG" != "all" ]; then
    if [ -n "$sched" ]; then
      [ "$sched" = "$TAG" ] || return 0
    else
      [ "$TAG" = "$BALUARD_SCHEDULE" ] || return 0
    fi
  fi

  # mirror is the default: it needs no vault membership and no master
  # password. zip/bldbak/json clone through the CLI, which enrolls this
  # box as a vault device (requires the vault owner to invite it).
  local format="${VAULT_FORMAT:-mirror}"
  local keep="${VAULT_RETENTION:-$BALUARD_RETENTION}"

  if [ "$format" = "mirror" ]; then
    # Read-only git mirror of the vault repo: encrypted content plus full
    # history with no vault membership, no enrollment and no master
    # password. For vaults this box has not joined as a device (the CLI's
    # clone-url enrolls at clone time, which an uninvited device cannot do).
    local mdir="$BALUARD_DATA_DIR/mirrors/$slug.git" ask=""
    mkdir -p "$BALUARD_DATA_DIR/mirrors" "$BACKUP_ROOT/$slug"
    case "$VAULT_URL" in
      https://*@*)
        log "[$slug] FATAL: put the token in VAULT_GIT_TOKEN, not in the URL"
        return 1
        ;;
      ssh://*|git@*)
        # Plain git honors GIT_SSH_COMMAND; a per-vault key beats the
        # shared agent (GitHub accepts only the first key it likes).
        if [ -n "${VAULT_SSH_KEY:-}" ]; then
          export GIT_SSH_COMMAND="ssh -i $VAULT_SSH_KEY -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes"
        else
          export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=yes"
        fi
        ;;
      https://*)
        local tok="${VAULT_GIT_TOKEN:-${BALUARD_GIT_TOKEN:-}}"
        if [ -z "$tok" ]; then
          log "[$slug] FATAL: https mirror needs VAULT_GIT_TOKEN (or BALUARD_GIT_TOKEN)"
          return 1
        fi
        # Token reaches git via a short-lived askpass file, never argv.
        ask="$BALUARD_DATA_DIR/mirrors/.askpass.$$"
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
    # A VAULT_URL change must not silently keep backing up the old remote.
    if [ -d "$mdir" ] && [ "$(git --git-dir "$mdir" config remote.origin.url 2>/dev/null)" != "$VAULT_URL" ]; then
      log "[$slug] remote changed; re-cloning mirror"
      rm -rf "$mdir"
    fi
    local mfail=""
    if [ -d "$mdir" ]; then
      # gc.auto=0: a background repack during the archive tears the zip.
      git --git-dir "$mdir" -c gc.auto=0 fetch --all --prune >/dev/null 2>&1 || mfail="mirror fetch failed"
    else
      git clone --mirror --quiet "$VAULT_URL" "$mdir" 2>/dev/null || mfail="mirror clone failed (check key/token and pinned known_hosts)"
    fi
    rm -f "$ask"
    unset GIT_SSH_COMMAND GIT_ASKPASS GIT_ASKPASS_TOKEN tok
    if [ -n "$mfail" ]; then
      log "[$slug] FATAL: $mfail"
      return 1
    fi
    local mstamp mout
    mstamp="$(date '+%Y%m%d-%H%M%S')"
    mout="$BACKUP_ROOT/$slug/$slug-$mstamp.zip"
    # Archive to a .partial name so a failed run never leaves a valid-looking
    # backup on the share; prune only ever sees completed files.
    (cd "$mdir" && zip -qr "$mout.partial" .) || { log "[$slug] FATAL: zip failed"; rm -f "$mout.partial"; return 1; }
    unzip -tqq "$mout.partial" >/dev/null || { log "[$slug] FATAL: zip integrity check failed"; rm -f "$mout.partial"; return 1; }
    mv -f "$mout.partial" "$mout"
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
    # or unlock; archiving it carries the full history and is restorable by
    # re-associating the folder. Entry exports are not possible without a
    # working clone, so bldbak/json stay out.
    case "$format" in
      zip|mirror) ;;
      *) log "[$slug] FATAL: folder vaults support zip or mirror only (got: $format)"; return 1 ;;
    esac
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

  # Clone auth: the daemon clones with ITS OWN environment, so a
  # container-wide BALUARD_GIT_TOKEN (set at container start) reaches it;
  # a per-vault VAULT_GIT_TOKEN exported here does not. Per-vault tokens
  # are a mirror-path feature. ssh keys come from the ssh-agent started by
  # the entrypoint (libgit2 only does agent auth): /config/ssh/*.key.

  if [ ! -d "$BALUARD_DATA_DIR/vaults/$daemon_slug" ]; then
    log "[$slug] first run: cloning from remote"
    baluard sync clone-url "$VAULT_URL" || {
      log "[$slug] FATAL: clone failed (the CLI enrolls this box as a vault device; the owner must invite it via 'baluard members invite' + 'members stage' + 'members approve-join', or use VAULT_FORMAT=mirror which needs no membership)"
      return 1
    }
  else
    log "[$slug] pulling latest"
    baluard --vault "$daemon_slug" sync pull || { log "[$slug] FATAL: pull failed"; return 1; }
  fi

  mkdir -p "$BACKUP_ROOT/$slug"
  stamp="$(date '+%Y%m%d-%H%M%S')"

  case "$format" in
    zip)
      out="$BACKUP_ROOT/$slug/$slug-$stamp.zip"
      (cd "$BALUARD_DATA_DIR/vaults/$daemon_slug" && zip -qr "$out.partial" .) || { log "[$slug] FATAL: zip failed"; rm -f "$out.partial"; return 1; }
      unzip -tqq "$out.partial" >/dev/null || { log "[$slug] FATAL: zip integrity check failed"; rm -f "$out.partial"; return 1; }
      mv -f "$out.partial" "$out"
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
# Backups hold encrypted secrets: default to owner-only file modes.
umask 077
mkdir -p "$BACKUP_ROOT"
# One pass at a time: cron lines and run-on-start could overlap; a second
# caller exits cleanly instead of racing the update or the git mirrors.
mkdir -p "$BALUARD_DATA_DIR/run"
exec 9>"$BALUARD_DATA_DIR/run/backup.lock"
if ! flock -n 9; then log "another backup pass is running; skipping"; exit 0; fi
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
