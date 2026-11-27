# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project adheres to [Semantic Versioning](https://semver.org/).

## [1.0.0] - 2026-11-26

### Added

- Initial release. Self-contained amd64 container: baluard CLI + daemon (pinned from the official GitHub release, SHA256SUMS-verified), cron scheduler with daily/weekly/monthly/custom presets, and per-vault drop-in config in `vaults.d`.
- Three backup formats per vault: `zip` of the vault folder (default; encrypted content, no master password needed), `bldbak` passphrase-encrypted export, `json` plaintext export.
- Retention per vault (default: keep last 5), pruning only this tool's own timestamped files.
- Per-vault schedule overrides, custom cron expression support, failure webhook, optional in-place CLI auto-update, PUID/PGID mapping, Unraid CA template.
