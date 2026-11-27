# baluard-unraid repo rules

Docker box that backs up Baluard vaults on a schedule to an Unraid share. Image at `ghcr.io/baluard-org/baluard-unraid`. GPL-3.0.

## Layout

- `Dockerfile` — debian:trixie-slim (release binaries need GLIBC 2.39; bookworm has 2.36), downloads the official baluard CLI + daemon binaries at build time, checksum-verified against the release `SHA256SUMS`
- `baluard.version` — pinned upstream CLI release (no `v` prefix). Single version source. The Dockerfile `ARG BALUARD_VERSION` default MUST match this file
- `entrypoint.sh` — appuser setup, daemon supervision, cron generation from `BALUARD_SCHEDULE` + per-vault `VAULT_SCHEDULE` overrides
- `scripts/backup.sh` — the job: clone-or-pull, snapshot (`zip` | `bldbak` | `json`), retention, failure webhook
- `config/vaults.d.example/` — annotated per-vault drop-in example
- `template/baluard-unraid.xml` — manual-install template for `templates-user/` on the flash drive. Repository pinned to the current release; MUST be bumped each release
- `templates/baluard-unraid.xml` — Community Applications store template (`:latest`, raw-URL self-reference). Repository tag stays fixed; do NOT bump per release
- `ca_profile.xml` — CA repository profile (required at repo root by the official starter schema)
- `.github/workflows/release.yml` — manual dispatch only, pushes to ghcr.io with tags `:<version>`, `:<version>-bl<baluard>`, `:latest`

## Commands

```
just check   # bash -n, shellcheck, xmllint — run before any commit that touches scripts or template
just build   # local amd64 build
```

Test changes end-to-end in a throwaway container with a scratch vault; NEVER point a test at real vaults on this machine or production data anywhere.

## Conventions

- Shell: `set -euo pipefail`, quoted vars, `[[ ]]`/`case` over test/string soup, shellcheck-clean
- Markdown prose: 1 paragraph = 1 line, no column wrapping
- Comments only for non-inferable WHY (constraints, invariants, security reasoning)

## Security invariants

- Never log or echo `VAULT_PASSWORD`, `BALUARD_BACKUP_PASSPHRASE`, tokens, or any secret; passwords are unset immediately after use
- Retention deletion is anchored: only files matching `<slug>-<YYYYmmdd>-<HHMMSS>.<ext>` inside the vault's own backup subfolder, created by this tool. Never delete by broader patterns
- The `zip` code path must stay master-password-free: it only archives encrypted vault bytes
- Secrets enter the container only via env vars and `/config/vaults.d/*.env` (user-owned); nothing secret is committed to this repo

## Release flow

1. If the upstream CLI moved: bump `baluard.version` AND the Dockerfile `ARG` default in the same commit, run `just check && just build`
2. Update `template/baluard-unraid.xml` `Repository` tag to the new release version
3. Add a CHANGELOG entry
4. Dispatch the `release` workflow with the new release version (manual only, no tag triggers)
5. Tag the release commit to match the version

Only `template/` (manual install) carries the pinned tag; the CA store template in `templates/` always points at `:latest` and needs no release edit.

## Community Applications listing (planned)

Files are staged per the official starter schema (unraid/unraid-community-apps-starter): root `ca_profile.xml` + `templates/baluard-unraid.xml`. The selfhosters template repo is deprecated for new submissions (maintainers' "intent to slow down" notice); the own-repo route is the supported path.

Before submitting via CA's `/submit` Validate + Scan on an Unraid box:

1. Create the baluard-org support thread on forums.unraid.net (CA requires forum support for own containers; GitHub issues do not qualify), then add it as `<Forum>` in `ca_profile.xml` and `<Support>` in `templates/baluard-unraid.xml`
2. Optionally add `<Beta>true</Beta>` while the Baluard product is 0.9.x
3. Decide whether to offer pinned image tags via a `<Branch>` block
