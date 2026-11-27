# vaults.d — vault drop-ins

One `.env` file per vault you want backed up. Copy `family.example.env` to your Unraid appdata dir (`/mnt/user/appdata/baluard-unraid/vaults.d/`), rename it, fill in `VAULT_URL` and the options you need. The container picks up new files on its next scheduled run, no restart needed. See the repo README for the full option reference.
