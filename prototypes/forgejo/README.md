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

## Away from home

`git.zebradil.dev` answers on the LAN only. Over the VPN, let git rewrite it to the VPN name:

```bash
git config --global url."https://git.ts.zebradil.dev/".insteadOf "https://git.zebradil.dev/"
```

## Secrets

`static/0.sops.yaml` holds `secretKey`, which encrypts data in the database, 2FA secrets included. Do not change it
after the first start. The other tokens are generated on the first start and kept in `custom/conf/app.ini` on the volume.

## Upgrades

Renovate stays on the current LTS major (`allowedVersions` in `renovate.yaml`). Forgejo refuses to start with a database
from a newer version, so make a backup before moving to the next major.
