# Architecture

How the pieces fit, and the rules that span more than one of them. The [README](./README.md) says what to run.

**Where things go:** a rule that affects more than one subsystem lives here. Everything about one subsystem lives in its file below. What broke and why goes in `docs/incidents/`.

## Map

| Subsystem | Main scripts | Read |
|---|---|---|
| Deploys | `gitops-deploy.sh` | [deploys](./docs/deploys.md) |
| Backup, restore, fresh start | `local-opt-backup.sh`, `bootstrap.sh`, `setup.sh`, `firewall-rules.sh`, `container-watcher.sh`, `git-perms.sh` | [recovery](./docs/recovery.md) |
| Cron and alerts | `cron-guard.py` | [cron-and-alerts](./docs/cron-and-alerts.md) |
| Repos, generated files, CI, Terraform | `backup-scripts-git.sh`, `generate-dashboards.sh` | [repos-and-ci](./docs/repos-and-ci.md) |
| Terminal assistant | `oracle.py` | [oracle](./docs/oracle.md) |
| Script headers | `doc-injector.py` | [doc-injector](./docs/doc-injector.md) |

## Rules

### Three paths I never rename

| Path | What it is | Set in |
|---|---|---|
| `/opt/rabbit-hole` | Symlink to my real scripts folder (`$HOME/scripts`) | `setup.sh` |
| `/opt/venv` | The Python virtualenv every script uses | `setup.sh` |
| `/opt/stacks` | Docker Compose stacks (separate repo) | `setup.sh` / `bootstrap.sh` |

The only thing allowed to move is `MY_SCRIPTS="$HOME/scripts"` in `setup.sh`. That's where the real files live, and `/opt/rabbit-hole` is just a nickname for it. If the real folder ever moves, that's the one line to change.

Renaming `/opt/rabbit-hole` itself is a bigger job. Every script that hardcodes it has to change, including `setup.sh`, which both creates the symlink and uses it (cron-guard symlink, `.env` checks, systemd `ExecStart`).

If I ever do that rename, only search for the exact text `/opt/rabbit-hole`. Never touch plain `$HOME` or `$HOME/scripts`. They show up everywhere for unrelated reasons (dotfiles, `.ssh`, mkcert), and a blind find-and-replace would break them.

### `SERVER_IP` is the first DNS server

```json
"dns": ["${SERVER_IP}", "8.8.8.8", "1.1.1.1"],
```

`setup.sh` writes this into `daemon.json`. My domain is private and only my Unbound resolver can answer for it. Containers (Nextcloud, n8n) look it up to log in through Pocket ID. If Docker DNS or OIDC acts up, check this order first. [What happened when I got it wrong](./docs/incidents/2026-06-OIDC-broken-on-dns-change.md).

### Lock a repo before changing it

Any script that runs `checkout`, `pull`, `rebase` or `push` in a repo first takes a non-blocking `flock` on `<repo>/.git/sync.lock`, and skips the run if it's busy. Spacing out schedules is not enough.

### `main` changes only through PRs

The server reads `main` and never pushes to it. Generated files go to side branches. See [repos-and-ci](./docs/repos-and-ci.md).

### Every image is pinned to a full version and a digest

`image: name:X.Y.Z@sha256:...`. Postgres is the same in spirit: its versions are `X.Y`. A digest bump of a pinned tag is the same version rebuilt, so Renovate automerges all of them, stateful services included. Version bumps (patch, minor, major) of stateful services (databases, Nextcloud, n8n, Pocket ID, Uptime Kuma, RomM) stay manual: a bad one can migrate data that a revert won't undo. The same goes for the services everything else depends on (Pi-hole, Nginx Proxy Manager, Tinyauth), where a bad update means an outage or a lockout. Every other service automerges patches and digests only, so its minors and majors are manual too, and so are all GitHub Actions updates. Anything that needs me gets the `manual-merge` label and a Telegram ping. A floating tag like `mariadb:13.1` breaks this, because a digest bump can then be a real release.

Automerges only happen inside Renovate's automerge window (waking hours). A PR I merge by hand can land at any time. The deployer warns before it restarts anything, and `/hold` cancels it. See [deploys](./docs/deploys.md) and [repos-and-ci](./docs/repos-and-ci.md).

### A backup stops Docker

The weekly backup holds `/tmp/local-opt-backup.lock` for its whole run. Anything that touches containers or `/opt/stacks` must stay out while it's held; the deployer checks it at the start of a run and again after its grace wait.

### Check who owns a symlink with `-L`

`/opt/rabbit-hole` is made with `sudo ln -sf "$MY_SCRIPTS" /opt/rabbit-hole`, so the link itself is owned by root, even though the folder it points to is mine.

`stat` doesn't follow symlinks by default (same as `ls -l`), so checking the bare link gives you root:

```bash
stat -c '%U' /opt/rabbit-hole       # → root  (the link's own owner, wrong)
stat -c '%U' /opt/rabbit-hole/.     # → you   (trailing dot follows the link, right)
stat -L -c '%U' /opt/rabbit-hole    # → you   (explicit flag, clearest to read)
```

This only matters when the symlink is the *last* part of the path. Anything reached *through* it, like `/opt/rabbit-hole/some_file` or `${BASH_SOURCE[0]}` when a script is run as `/opt/rabbit-hole/script.sh`, is resolved automatically. That's why `local-opt-backup.sh` (`stat -c '%U' "${BASH_SOURCE[0]}"`) and `vergil.py` (`Path(__file__).resolve().owner()`) work fine: the file isn't a symlink, only a folder earlier in the path is.

The one place it really matters is `task_nextcloud()` in `container-watcher.sh`. It uses `stat -L -c '%U' /opt/rabbit-hole` to find the real owner before a `sudo -u` call. Without `-L`, it would quietly run as root.