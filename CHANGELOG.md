# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed

- Backup size in logs comes from stat, not du (shfs misreports).

## [Unreleased]

### Fixed

- Backup size in logs comes from stat, not du (shfs misreports).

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
