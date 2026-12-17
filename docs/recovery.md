# Backup and recovery

## What the weekly backup does (`local-opt-backup.sh`)

1. **Checks before touching Docker:** the exclude file exists, the recipients file is tracked in git and matches `origin/main`, and a test encryption round-trips.
2. Warns on Telegram and waits 5 minutes (scheduled runs only).
3. Records the running stacks, arms a 120-minute rescue timer (`local-opt-backup-recover.sh`), then stops the stacks and Docker.
4. Archives the stacks, `ctrl_s_master`, `scripts`, `~/.ssh`, the mkcert CA, `/etc/ssh` and Tailscale state into an age-encrypted `tar.zst`.
5. Restarts Docker and the stacks, verifies the archive, keeps the newest 2 locally.
6. Uploads to B2, prunes old offsite copies, and checks container health.

## Encryption

Recipients are post-quantum (ML-KEM-768/X25519) public keys. The private key stays in my password manager, so a compromised server can't open retained archives.

To verify each archive, the script makes a one-time key pair held only in a shell variable, and adds it as an extra recipient. It then checks the header and recipient count, decrypts and lists the whole archive, and confirms every backup path is present. A bad archive is deleted.

This does **not** prove my real recovery key works. Test that with an actual restore. A root compromise during the run could also read the one-time key.

I deleted the older X25519-only archives: re-encrypting doesn't protect a copy someone already took.

## `age` is pinned

**`age` is pinned, not installed from apt.** The Ubuntu package on my server is 1.2.1, while I need upstream 1.4.0. The important difference is that 1.4.0 makes post-quantum keys the default. An apt-installed copy on a rebuilt server could therefore leave me unable to read my backups. So `bootstrap.sh` installs the pinned version in Phase 0, for both Full Recovery and Fresh Start:

```bash
AGE_VERSION="v1.4.0"
AGE_SHA256="<sha256 of age-v1.4.0-linux-amd64.tar.gz>"
```

The tarball is downloaded from the GitHub release, checked against the pinned SHA-256, and installed to `/usr/local/bin`. A mismatch stops the bootstrap. The restore step calls `/usr/local/bin/age` by its full path, so it can't accidentally pick up an older copy. I also purge apt's `age`, so it doesn't appear in `my_installed_apps.txt` and get reinstalled by `setup.sh`.

**Bumping the version.** On my PC, I verify the new release's `.proof` file with `sigsum-verify`, using the keys and policy in `SIGSUM.md` at that release tag. Then I calculate and pin the tarball's SHA-256. The restore process only needs that pinned hash to check the download; it doesn't need Sigsum installed.

The pin is `linux-amd64` only; an ARM restore stops at the architecture check.

## Offsite copies

- The server has an upload key. A separate read-only restore key lives only in my password manager. A leaked restore key yields only encrypted files.
- Archives older than `OFFSITE_KEEP_DAYS` (30) are pruned, always keeping the newest `OFFSITE_MIN_COPIES` (3). `rclone deletefile` hides the file on B2; the bucket lifecycle rule removes it later.
- A skipped or failed upload or prune sends a Telegram warning. The local backup still counts.

**Why the bucket path is in the script and not in `.env`.** I would rather keep configuration in `.env`, but `bootstrap.sh` is downloaded with `curl` onto an empty server, and the `.env` is inside the archive it is trying to fetch. So the bucket path is a variable at the top of `bootstrap.sh` (`B2_TARGET`). It is not a secret: the bucket is private and every request needs a key.

**How the secrets are handled.** The restore key ID and application key are entered at a prompt with `read -s` (nothing is echoed or saved in shell history), handed to rclone as environment variables (`RCLONE_CONFIG_B2_*`) so no `rclone.conf` is written, and unset right after the download. After recovery, the normal upload key is configured again on the rebuilt server.

A full restore from B2 onto a wiped VM took about 27 minutes (14 OS install, 12 stack restore).

## Restoring ownership: numbers, not names

Restore doesn't trust usernames. It uses numeric IDs, and tracks UID and GID separately because they don't always match up.

**At backup** (`local-opt-backup.sh`):
```bash
SCRIPT_OWNER=$(stat -c '%U' "${BASH_SOURCE[0]}")
echo "$(id -u "$SCRIPT_OWNER"):$(id -g "$SCRIPT_OWNER")" > /tmp/backup-uid.txt
```
That pair of numbers goes inside the encrypted archive.

**At restore** (`bootstrap.sh`):
```bash
IFS=: read -r B_UID B_GID < /tmp/backup-uid.txt
sudo find "$DIR_STACKS" "$DIR_SCRIPTS" "$DIR_CTRL" "$HOME/.ssh" \
    \( -uid "$B_UID" -o -gid "$B_GID" \) \
    ! \( -uid "$(id -u)" -a -gid "$(id -g)" \) \
    -exec chown "$(id -u):$(id -g)" {} +
```

Why both numbers: a new machine usually gives the first user UID 1000 again, but the GID can differ if another group already took that number. Checking only UID would miss that. So I look for anything still carrying *either* old number and fix it unless it's already correct on both.

It only touches a few private folders, so it can't reach things that rightfully belong to someone else, like container users (`www-data:33`).

## Permissions Git forgets (`git-perms.sh`)

Git keeps only the executable bit. On a fresh clone, `custom-cont-init.d` scripts (which must be `755 root:root`) lose their owner and secret files lose `600`, and containers fail quietly.

Each repo commits a `.git-perms` file instead of hardcoding fixes in `setup.sh`. It lists tracked files and their folders only where owner or mode differs from the default (the repo owner, `644` or `755`). The repo owner is stored as `@USER:@GROUP`; other owners are kept as they are. `backup-scripts-git.sh` saves it daily and `bootstrap.sh` applies it after cloning.

## Fresh Start: SSH traps

### Inbound and outbound access are separate
* **Inbound (laptop → server):** only needs your laptop's **public key** in `~/.ssh/authorized_keys`. The server should never hold your personal private keys.
* **Outbound (server → Git):** uses a separate deploy private key, used only for that.
* **The lockout gate:** `bootstrap.sh` stops in Phase 1B if `~/.ssh/authorized_keys` is missing or empty. `setup.sh` sets `PasswordAuthentication no`, so without that file you would be locked out for good.

### `known_hosts` freezes the script
On a fresh OS there's no `~/.ssh/known_hosts`. The first `git clone git@github.com` asks "Are you sure you want to continue connecting (yes/no)?". `bootstrap.sh` sends its output through `quietly` (`>> "$LOGFILE" 2>&1`), so nobody can answer, and the script hangs forever.
* **Fix:** Phase 2 runs `ssh-keyscan -H` for GitHub first, so `known_hosts` is filled in before any Git command.

### `ssh -T` fails under `pipefail`
`ssh -T git@github.com` prints "You've successfully authenticated" but **exits with code `1` on purpose**, since Git hosts give no shell. Under `set -euo pipefail`, piping it straight (`ssh -T ... 2>&1 | grep ...`) counts that `1` as a failure, so the test fails even when your keys are fine.
* **Fix:** save the output first with `|| true` (`GIT_TEST=$(ssh -T ... 2>&1 || true)`), then run `grep` on it.
