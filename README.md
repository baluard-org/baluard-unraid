# baluard-unraid

Scheduled backups of [Baluard](https://baluard.app) vaults, packaged as a single Unraid-friendly Docker container. The box clones each vault from its git remote, snapshots it on a schedule, and keeps the last N backups per vault on the Unraid share of your choice.

No daemon on your PC, no browser tab left open: backups run even when every device is offline, because the vault lives in a git repo and the backup box pulls from the remote directly.

## How it works

One container, three moving parts: the baluard CLI (pinned from the official GitHub release at build time), the baluard daemon it talks to, and a cron scheduler. You configure each vault by dropping one `.env` file into a folder. That is the whole setup.

Each vault drop-in chooses:

- the git clone URL of the vault
- the backup format: `zip` (default), `bldbak` (encrypted export), or `json` (plaintext export)
- how many backups to keep (default 5, or all)
- an optional per-vault schedule override (`daily`, `weekly`, `monthly`)

The container-level schedule is `daily` (03:00), `weekly` (Sundays 03:00), `monthly` (1st 03:00), or any custom cron expression.

## Backup formats

| Format | What lands on the share | Master password needed | Vault membership needed | Restore |
| --- | --- | --- | --- | --- |
| `mirror` (default) | Zip of a bare git mirror of the vault repo | No | No — read-only access is enough | Unzip, then `sync clone-url` the same remote and join as a device |
| `zip` | Zip of the CLI's working vault clone, including git history | No | Yes — the box joins as a device (first clone needs the owner's invite) | Unzip, then open the folder with Baluard (`baluard open <folder>`) |
| `bldbak` | Baluard's encrypted export, restorable into any Baluard vault | Yes | Yes | `baluard import baluard-encrypted <file>` with the backup passphrase |
| `json` | Plaintext export of all entries | Yes | Yes | `baluard import baluard <file>` |

`mirror` is the default because it works for every vault the box can read from git, with no membership and no master password: the vault's content is already encrypted at rest, so a mirror is safe on the share. `json` mode writes readable secrets to the share; use it only if you understand and accept that. All backup files are written mode 600 (owner-only).

Notes: `zip` and `bldbak` clone through the baluard CLI, which enrolls this box as a vault device on the first clone; an uninvited device cannot enroll, so those formats need the vault owner to invite the box (`baluard members invite` + `members stage` + `members approve-join`). `bldbak` and `json` also need the master password in the drop-in, plus the 24-word recovery phrase once for the enrollment (`VAULT_RECOVERY_PHRASE`). Folder-sync vaults (`VAULT_FOLDER`) support `zip` and `mirror`.

## Quick start

1. Get the template into Unraid's Docker tab. Download [`templates/baluard-unraid.xml`](https://raw.githubusercontent.com/baluard-org/baluard-unraid/main/templates/baluard-unraid.xml) and drop it into the flash drive's template folder, named `my-baluard-unraid.xml`:

   - Through the network share, no terminal needed: open `\\<server>\flash` (or `flash` on `//<server>/flash`) in your file manager, create `config/plugins/dockerMan/templates-user/` if it does not exist, and save the file there.
   - Then in the Unraid web UI: **Docker** tab -> **Add Container** -> pick `my-baluard-unraid` in the Template dropdown -> **Apply**.

   A Community Applications store listing is planned (submission files are already in this repo under `templates/` and `ca_profile.xml`); once listed, installing is just **Apps** tab -> search "baluard" -> **Install**, with no file copying at all.
2. Map `/config` to `/mnt/user/appdata/baluard-unraid` and `/backups` to the share where backups should land.
3. Give the container read access to your vault repos: create a fine-grained GitHub token with `Contents: read` on the vault repos (GitLab/Codeberg PATs work the same way) and set it as `Git Token` in the template.
4. Copy `config/vaults.d.example/family.example.env` to `/mnt/user/appdata/baluard-unraid/vaults.d/family.env`, set `VAULT_URL`, and adjust the options you need. Repeat for every vault.
5. Set `Run On Start` to `true` once, start the container, and watch the logs (`docker logs baluard-unraid`). You should see one backup per vault land in `/backups/<slug>/`. Turn `Run On Start` back off.

The container needs no published ports. It is pure cron + CLI.

## Vault drop-in reference

Every `*.env` file in `/config/vaults.d/` is one vault. Options (full annotated example in `config/vaults.d.example/`):

| Variable | Required | Default | Meaning |
| --- | --- | --- | --- |
| `VAULT_URL` | yes | | Git clone URL: `https://...` or `git@...` |
| `VAULT_FOLDER` | no | | Folder-sync vault: local folder with a bare `<slug>.git` repo (zip format only) |
| `VAULT_SLUG` | no | repo name | Backup folder name on the share (the daemon slug always derives from the repo name) |
| `VAULT_FORMAT` | no | `zip` | `zip`, `bldbak`, or `json` |
| `VAULT_PASSWORD` | for `bldbak`/`json` | | Master password of the vault |
| `VAULT_RECOVERY_PHRASE` | no | | 24-word recovery phrase; one-time device enrollment when backing up a fresh clone with `bldbak`/`json` |
| `VAULT_BACKUP_PASSPHRASE` | no | container-level | Passphrase for this vault's `.bldbak` files |
| `VAULT_RETENTION` | no | `BALUARD_RETENTION` | Backups to keep; `0` = keep all |
| `VAULT_SCHEDULE` | no | container-level | `daily`, `weekly`, or `monthly` |
| `VAULT_GIT_TOKEN` | no | | Per-vault https token — `mirror` format only. The CLI's clone runs in the daemon, which only sees the container-wide `BALUARD_GIT_TOKEN` |
| `VAULT_SSH_KEY` | no | | Path to a key inside the container (under `/config/ssh/`) used ONLY by this vault's `mirror` clones, instead of the shared agent |

Drop-ins are re-read on every run: add, edit, or remove a file and the next scheduled run follows. No restart needed. New per-vault schedules do need a container restart, because the cron lines are generated at startup.

## ssh vaults

For `ssh://` or `git@` clone URLs: put the private key as a passphrase-less `*.key` file in `/config/ssh/` (mapped from `/mnt/user/appdata/baluard-unraid/ssh/`) and the entrypoint loads every key into the ssh-agent the daemon uses for clones. Read-only deploy keys are the right scope. Baluard enforces strict ssh host keys and fails closed: seed `/config/.ssh/known_hosts` once with GitHub's published keys, or the clone refuses:

    curl -s https://api.github.com/meta \
      | grep -o '"ssh-[a-z0-9-]* [A-Za-z0-9+/=]*"' | tr -d '"' | sed 's/^/github.com /' \
      > /mnt/user/appdata/baluard-unraid/.ssh/known_hosts

## Container variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `BALUARD_SCHEDULE` | `daily` | `daily`, `weekly`, `monthly`, or `custom` |
| `BALUARD_CRON` | | Cron expression, used when the schedule is `custom` |
| `BALUARD_RETENTION` | `5` | Backups kept per vault when the drop-in does not override |
| `BALUARD_GIT_TOKEN` | | Container-wide https token for vault clones |
| `BALUARD_BACKUP_PASSPHRASE` | | Container-wide `.bldbak` passphrase |
| `BALUARD_AUTO_UPDATE` | `true` | Update the baluard CLI in place before each run (GitHub releases). The image tag is the version floor. |
| `BALUARD_RUN_ON_START` | `false` | Run a full pass at container start |
| `BALUARD_WEBHOOK_URL` | | POSTs `{vault, status, time}` JSON here when a vault fails (Discord, Slack, ntfy, ...) |
| `PUID` / `PGID` | `99` / `100` | Unraid `nobody:users`; backups are written as this user |
| `TZ` | `Etc/UTC` | Schedule times and backup filenames |

## Schedules

Preset times: `daily` 03:00, `weekly` Sunday 03:00, `monthly` 1st 03:00, in the container's `TZ`. With `BALUARD_SCHEDULE=custom`, set `BALUARD_CRON` to any cron expression. A vault that sets `VAULT_SCHEDULE` runs on its own cadence; vaults without one follow the container schedule. Retention runs after every backup and only deletes files this tool created (`<slug>-<timestamp>.<ext>` inside the vault's own subfolder).

## Logs and health

Logs go to `docker logs` (scheduled cron runs stream there too) and to `/config/logs/`. The container health check pings the baluard daemon. The failure webhook sends both Slack (`text`) and Discord (`content`) fields. A failing vault does not stop the others; the run exits non-zero and fires the failure webhook if configured.

## Security notes

- The default `zip` mode never stores your master password anywhere; the container can restore nothing and read no entries, it only archives encrypted bytes. This is the recommended mode.
- `bldbak`/`json` modes need the master password in the drop-in file. Keep `vaults.d` out of any sync you do not control and keep file permissions tight (`600`).
- The image verifies the baluard CLI download against the official release `SHA256SUMS` at build time.
- Backups on an Unraid share are only as private as your LAN and share ACLs. For off-site protection, the vault's git remote is already the primary copy; these snapshots are the second copy. Add a third (cloud or cold storage) if the data matters.

## Development

```
just check   # shellcheck + xmllint
just build   # local amd64 image (pins baluard.version)
```

Release flow: bump `baluard.version` if the CLI moved, dispatch the `release` workflow with the new release version, tag the commit to match. See `AGENTS.md` for repo rules.

## License

GPL-3.0, like Baluard. See [LICENSE](LICENSE).
