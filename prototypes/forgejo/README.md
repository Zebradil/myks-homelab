# forgejo

Git forge for private repositories: one pod, SQLite, everything on one volume. It is served on the LAN and VPN only and
speaks git over HTTPS only.

## First login

Registration is off, so create the account in the pod. The command prints a random password:

```bash
kubectl -n forgejo exec -it deployment/forgejo -- \
  forgejo admin user create --admin --username <name> --email <email> --random-password --must-change-password
```

Two-factor authentication is required for every account: Forgejo asks for the enrolment right after the first login.
Git then needs an access token (Settings, Applications) as the password.

A lost second factor can be removed from the cluster, after which Forgejo asks for a new enrolment:

```bash
kubectl -n forgejo exec deployment/forgejo -- forgejo admin user reset-mfa --username <name>
```

## Away from home

`git.zebradil.dev` answers on the LAN only. Over the VPN, let git rewrite it to the VPN name:

```bash
git config --global url."https://git.ts.zebradil.dev/".insteadOf "https://git.zebradil.dev/"
```

The rewrite is permanent and needs the VPN to be up, at home too. Remove it once back on the LAN:

```bash
git config --global --unset url."https://git.ts.zebradil.dev/".insteadOf
```

## Secrets

`static/0.sops.yaml` holds `secretKey`, which encrypts data in the database, 2FA secrets included. Do not change it
after the first start. The other tokens are generated on the first start and kept in `custom/conf/app.ini` on the volume.

## Backup

`ytt/backup.ytt.yaml` backs up the `data` volume nightly with `lib/_ytt_lib/backup`. A snapshot contains:

- `/backup/gitea.db`: consistent copy of the database
- `/var/lib/gitea/...`: repositories, attachments, avatars, keys and `app.ini`. The live `gitea.db*`, search indexes,
  queues and repository archives are left out; Forgejo rebuilds the last three.

Credentials and the restic password live in `static/backup.sops.yaml`. The password is also kept in 1Password, item
`backup-forgejo`. A snapshot includes `app.ini` with the `SECRET_KEY`, so it can be restored without this repository.

### Checking a backup

With the restic environment exported (see `lib/_ytt_lib/backup/README.md`):

```bash
restic snapshots --host forgejo
restic dump latest --host forgejo /backup/gitea.db > gitea.db
sqlite3 gitea.db 'PRAGMA integrity_check; SELECT owner_name, name FROM repository;'
```

### Restoring

Follow the runbook in `prototypes/vaultwarden/README.md` with these changes: namespace, deployment and `--host` are
`forgejo`, the volume is mounted at `/var/lib/gitea`, and the Job runs this script:

```bash
set -eu
restic restore latest --host forgejo --target /tmp/restore
cp -a /tmp/restore/var/lib/gitea/. /var/lib/gitea/
cp /tmp/restore/backup/gitea.db /var/lib/gitea/data/gitea.db
```

When restoring over an existing volume, delete `gitea.db-wal` and `gitea.db-shm` in `/var/lib/gitea/data` before starting
Forgejo: they belong to the old database.

## Upgrades

Renovate stays on the current LTS major (`allowedVersions` in `renovate.yaml`). Forgejo refuses to start with a database
from a newer version, so make a backup before moving to the next major.
