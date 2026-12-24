# Deploys (`gitops-deploy.sh`)

Runs every 15 minutes: pulls merged changes into `/opt/stacks`, redeploys what changed, verifies it and rolls back on failure.

## When it does nothing

- A hold file exists (`gitops-hold [minutes]`, or `/hold` in Vergil). An expired hold is removed and announced.
- The weekly backup holds its lock. This is checked at the start of a run and again after the grace wait.
- Another process holds `.git/sync.lock`.
- The checkout isn't on `main`.

## A run

1. `git fetch origin main` (3 tries) and record that exact commit.
2. Only stacks whose `compose.yml` changed are picked up. A change to any other file does not redeploy.
3. Send a Telegram notice naming each stack and its changed services (`arrs: prowlarr`). The success and rollback messages use the same names. A stack shows without services if none can be singled out (e.g. only a comment or network changed). With `GITOPS_GRACE` set, wait that long first, holding `.git/sync.lock` the whole time. A hold set, or a backup started, in that window cancels the run before anything is pulled. `--now` skips the wait.
4. Rebase onto the recorded commit. Later commits wait for the next run. Uncommitted changes to tracked files stop the rebase (see [When it fails](#when-it-fails)).
5. For each changed stack that has running containers (stopped stacks stay off):
   - `docker compose pull` (3 tries), one image at a time.
   - Record a baseline of the running version.
   - `up -d --wait` (`WAIT_TIMEOUT`, default 300 s).
   - Watch for restarts for `SOAK_SECONDS` (30), check container states, then compare with the baseline within `PROBE_TIMEOUT` (300 s).
6. On success, save `compose.yml` as last known good and remove the superseded images.

## Holding, resuming and deploying now

| Control | What it does |
|---|---|
| `GITOPS_GRACE` (seconds, in `/opt/rabbit-hole/.env`) | Warning time before a deploy. `0` means notify and deploy at once. I run it at `300`. |
| `gitops-hold [minutes]`, Vergil `/hold [minutes]` | Writes an expiry time to `/tmp/gitops_hold`. |
| `gitops-hold-ctl.sh off`, Vergil `/resume` | Removes the hold file. |
| `gitops-deploy.sh --now` (also a Vergil command) | Skips the grace wait only. It still honours a hold and the backup lock, so after a hold: resume first, then `--now`. |

- A hold is checked at the start of a run and again after the grace wait. Setting one during the warning cancels the deploy cleanly: nothing was pulled, the merge waits on `main`, and the next run picks it up.
- Nothing watches the clock. An expired hold is only noticed by the next run, which removes it, announces "resumed" and carries on as normal: a new notice, a new grace wait, then the deploy. So a hold that ends deploys within one cron tick plus the grace time.
- Once the grace wait is over there is no cancelling. A deploy that has started runs to the end (and to a rollback, if it fails).
- Automerges happen whenever Renovate's automerge window allows, so those deploys can start at any time inside that window. A PR I merge by hand (the `manual-merge` ones) deploys on the next run whenever I merge it, window or not, so a deploy can start at any hour. See [repos-and-ci](./repos-and-ci.md).

## The baseline

Before updating, it records which declared TCP ports accept connections, which answer HTTP(S) below 500, and which `deploy.healthcheck` URLs pass. **Only checks that passed before the update can fail it.** A wrong rollback is worse than a missed one. Database, mail, SSH and DNS ports never get HTTP requests.

## Labels

Set on any service in a stack's `compose.yml`:

- `deploy.rollback=false`: for databases and one-way migrations. Still deployed, checked and retried, never rolled back.
- `deploy.healthcheck=http://<name>:<port>/<path>`: for apps where `/` proves little. Ignored with a warning if it fails on the running version.

## When it fails

- **Rebase fails** (uncommitted changes to tracked files, or a conflict with a local commit): one alert, then a pause file and `exit 0` so cron-guard stays quiet. Over SSH, check `git status` and commit through a PR or discard the change. The next run tries again.
- **Failed, rolled back:** `main` still has the bad change. Revert the PR, and don't run `docker compose up` in that folder until then.
- **Rollback failed:** manual work needed. Not retried.
- **Failed, not rolled back** (opted out, no last good file, or pull failed): retried every run. It exits non-zero only when the set of failed stacks changes.

Rollback uses the last good compose file rather than `git revert`, so the checkout stays equal to `origin/main`. It restores only that file: not data, other files or migrations.

## Limits

"Listening" and "answers HTTP" don't prove an app works. Containers that can't be probed get only the state and restart checks. Probing needs the host to reach Docker bridge networks (fine on Linux, not Docker Desktop).

## Checking by hand

- `gitops-deploy.sh --verify STACK`: run the checks on a live stack without deploying.
- `gitops-deploy.sh --probe CONTAINER [PORT]`: find a health path for the label.