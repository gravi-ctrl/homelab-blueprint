# Deploys (`gitops-deploy.sh`)

Runs every 15 minutes: pulls merged changes into `/opt/stacks`, redeploys what changed, verifies it and rolls back on failure.

## When it does nothing

- A hold file exists (`gitops-hold [minutes]`). An expired hold is removed and announced.
- The weekly backup holds its lock, or another process holds `.git/sync.lock`.
- The checkout isn't on `main`.

## A run

1. `git fetch origin main` (3 tries) and record that exact commit.
2. Only stacks whose `compose.yml` changed are picked up. A change to any other file does not redeploy.
3. Send a Telegram notice. With `GITOPS_GRACE` set, wait that long first; a hold set in that window cancels. `--now` skips the wait.
4. Rebase onto the recorded commit (`--autostash`). Later commits wait for the next run.
5. For each changed stack that has running containers (stopped stacks stay off):
   - `docker compose pull` (3 tries), one image at a time.
   - Record a baseline of the running version.
   - `up -d --wait` (`WAIT_TIMEOUT`, default 300 s).
   - Watch for restarts for `SOAK_SECONDS` (30), check container states, then compare with the baseline within `PROBE_TIMEOUT` (120 s).
6. On success, save `compose.yml` as last known good and remove the superseded images.

## The baseline

Before updating, it records which declared TCP ports accept connections, which answer HTTP(S) below 500, and which `deploy.healthcheck` URLs pass. **Only checks that passed before the update can fail it.** A wrong rollback is worse than a missed one. Database, mail, SSH and DNS ports never get HTTP requests.

## Labels

Set on any service in a stack's `compose.yml`:

- `deploy.rollback=false`: for databases and one-way migrations. Still deployed, checked and retried, never rolled back.
- `deploy.healthcheck=http://<name>:<port>/<path>`: for apps where `/` proves little. Ignored with a warning if it fails on the running version.

## When it fails

- **Rebase conflict:** one alert, then a pause file and `exit 0` so cron-guard stays quiet. Resolve it over SSH.
- **Failed, rolled back:** `main` still has the bad change. Revert the PR, and don't run `docker compose up` in that folder until then.
- **Rollback failed:** manual work needed. Not retried.
- **Failed, not rolled back** (opted out, no last good file, or pull failed): retried every run. It exits non-zero only when the set of failed stacks changes.

Rollback uses the last good compose file rather than `git revert`, so the checkout stays equal to `origin/main`. It restores only that file: not data, other files or migrations.

## Limits

"Listening" and "answers HTTP" don't prove an app works. Containers that can't be probed get only the state and restart checks. Probing needs the host to reach Docker bridge networks (fine on Linux, not Docker Desktop).

## Checking by hand

- `gitops-deploy.sh --verify STACK`: run the checks on a live stack without deploying.
- `gitops-deploy.sh --probe CONTAINER [PORT]`: find a health path for the label.
