# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed

- Drop-in values ending in "r" were silently truncated by the CRLF strip (`VAULT_FORMAT=mirror` became `mirro` and fell through to the CLI clone path). Regression test added to the smoke flow.

### Added

- OCI image labels (version, revision, created, source) so Unraid's Community Applications can show and track the image version.

### Fixed

- Backup size in logs comes from stat, not du (shfs misreports).

## [1.0.3] - 2026-11-27

### Fixed

- Scheduled cron runs now work: Debian cron passes almost no environment to jobs, so every job sources a generated root-owned `/config/run/cron-env.sh` before running, and job output is streamed to docker logs instead of into unsent cron mail. Only run-on-start passes were real before this.
- `self_update` no longer aborts the whole backup pass when GitHub is unreachable, verifies the new binary with a smoke test before swapping it in, extracts to a private temp dir, and waits for the daemon to come back after restart. A version mismatch no longer kills the root stage via a set -e misfire.
- `VAULT_FOLDER`-only drop-ins no longer crash on an unbound `VAULT_URL`.
- Drop-in parsing survives a last line without a trailing newline and CRLF files; a malformed line logs its line number, never its content.
- A bad per-vault `VAULT_SCHEDULE` is skipped with a note instead of crash-looping the container; `BALUARD_CRON` is field-count validated.
- `PUID=0` is rejected; the root-to-appuser re-exec carries a sentinel so it cannot loop.
- Webhook payloads now include both `text` and `content` (Slack and Discord), slug/status are stripped to JSON-safe characters, and a failed notification is logged instead of silenced.
- Mirror clones re-clone when `VAULT_URL` changes, reject credentials embedded in the URL, disable auto-gc during fetch, archive to `.partial` and rename only after the integrity check (also for CLI `zip`), and retention prunes by filename timestamp instead of mtime.
- `/backups` is no longer recursively re-owned on start; only `/config` is.
- Backups run one at a time (flock); overlapping schedules skip cleanly.
- Output files are mode 600 (umask 077): json exports and archives on the share are owner-only.

### Changed

- `VAULT_FORMAT` default is now `mirror` for git-URL vaults. `zip` clones through the CLI and therefore joins the vault as a device (needs the owner's invite); `mirror` needs only read access and no master password. Folder-sync vaults accept `zip` and `mirror`.
- Per-vault `VAULT_SSH_KEY` is back, for `mirror` only (plain git honors the key file; CLI clones stay agent-only).

## [1.0.2] - 2026-11-27

### Added

- `VAULT_FORMAT=mirror`: read-only git mirror backup for vaults this box has not joined. The CLI's `clone-url` enrolls the box as a vault device at clone time, and an uninvited device cannot write its enrollment (Baluard's peer-trust policy: join via `members invite` / `stage` / `approve-join`), so `zip` on a foreign vault fails. `mirror` clones with plain git instead: a read-only deploy key or token is enough, no membership, no master password, full history on the share. Restore by cloning the same remote and joining as a device.

## [1.0.1] - 2026-11-27

### Fixed

- ssh vault clones actually work now: the entrypoint starts an ssh-agent as the appuser and loads every `/config/ssh/*.key` into it (libgit2 only does agent auth, so key-file paths and GIT_SSH_COMMAND never reached the clone). The advertised `VAULT_SSH_KEY` drop-in key is gone; keys are files, not config.
- The daemon now inherits `HOME=/config` so its strict host-key check finds the `/config/.ssh/known_hosts` seed; without it the ssh trust check could never pass.

## [1.0.0] - 2026-11-26

### Added

- Initial release. Self-contained amd64 container: baluard CLI + daemon (pinned from the official GitHub release, SHA256SUMS-verified), cron scheduler with daily/weekly/monthly/custom presets, and per-vault drop-in config in `vaults.d`.
- Three backup formats per vault: `zip` of the vault folder (default; encrypted content, no master password needed), `bldbak` passphrase-encrypted export, `json` plaintext export.
- Retention per vault (default: keep last 5), pruning only this tool's own timestamped files.
- Per-vault schedule overrides, custom cron expression support, failure webhook, optional in-place CLI auto-update, PUID/PGID mapping, Unraid CA template.
