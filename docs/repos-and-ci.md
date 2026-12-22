# Repos, generated files, CI and Terraform

## Branch model

`main` in all three repos is protected by a ruleset (PR required, required checks, no force-push). Nothing automated pushes to it.

Before, `backup-scripts-git.sh` ran `git-auto-sync.py` over every repo each morning. That meant the server's working folder could reach `main` with no review or CI. For `/opt/stacks` that also meant reaching production, since the deployer pulls `main`.

What the 5 AM job does now:
* **Snapshots** (crontabs, `/etc/hosts`, package lists, APT sources, dotfiles, sshd drop-ins, and the `.config` folders listed in `TOOLS`) are copied into a temporary worktree of the unprotected `snapshots` branch. An allow-list `.gitignore` only lets through `run_once/system_configs` and `run_once/dotfiles`, and always excludes `.env`, `*.pem` and `*.key`. It commits only if something changed, then pushes. It's the same technique as the dashboards: a throwaway worktree shares the git data, so the main folder is never disturbed. `bootstrap.sh` restores these files in both modes.
* **Dashboards** go to `pages`, described below.
* **Drift report:** `git status --porcelain` on the three repos. It never commits. A new set of uncommitted changes exits non-zero once (so cron-guard alerts), then at most weekly while it lasts (the hash includes the ISO week). Real changes go through a branch and a PR.

Result: the server only *reads* `main` (the deployer pulls it), the only things it publishes are generated files on side branches, and no job needs a bypass to push directly. Anything that reaches the server without a PR shows up in the drift report instead of being pushed silently.

## Dashboards

Every day at 5am, `backup-scripts-git.sh` runs `generate-dashboards.sh`. The problem it solves: how do I commit new HTML to the `pages` branch without disturbing the main folder, which might have real unfinished work in it?

The answer is a temporary git worktree instead of switching branches:
```bash
git -C "$CURRENT_REPO" worktree add "$CURRENT_WORKTREE" pages
git -C "$CURRENT_WORKTREE" pull --rebase origin pages
cp "$temp_html" "$CURRENT_WORKTREE/index.html"
```
A worktree is a second checkout that shares the same git data. Commits made there are real commits on `pages`, but the main folder's branch and uncommitted changes are never touched. A `trap ... EXIT INT TERM` always removes the worktree (`rm -rf` + `worktree prune`), however the script ends.

`homelab_dash.py` builds the homelab page from the `@DESCRIPTION`, `@FREQUENCY`, `@USES_ENV` and `@CAPABILITIES` headers of the scripts, plus the crontab snapshots in `run_once/system_configs`. The crontab decides the schedule; the header is only a fallback. It also compares each script's environment variables with `.env.example` and flags any missing or unused ones. A script without `@DESCRIPTION` is flagged as undocumented.

Only two repos get a dashboard: `/opt/rabbit-hole` (`homelab_dash.py`) and `/opt/stacks` (`docker_dash.py`). The commit message is `Auto-update dashboard [skip ci]`.

### Alarm-once flags

A problem exits 1 the first time, so cron-guard alerts. A flag file `.git/dash-alarm-<key>` then keeps later runs silent until the problem is gone. The keys are `worktree` (can't attach `pages`, usually because it's checked out in the main folder), `conflict` (the `pages` rebase conflicts with `origin/pages`), `stage` and `commit`. For a conflict, the alert gives the reset command: `git branch -f pages origin/pages`. That discards the unpushed local dashboard commit, which regenerates next run.

There's also a noise problem. Every dashboard has a `Generated <timestamp>` line that changes on every run. Committing that daily would bury real changes. So:
```bash
git diff --cached --quiet -I '>[Gg]enerated 20'
```
`git diff -I<regex>` ignores a change if every changed line matches the pattern. On a day where only the timestamp changed, it sees "nothing real changed" and skips the commit.

The push at the end is deliberate. `backup-scripts-git.sh` runs `git push origin pages` for both repos. It skips the push while a `dash-alarm-*` flag exists in the repo's `.git` (a known problem that already alerted, like a rebase conflict), so a stuck dashboard fails loudly once instead of every morning. Nothing else pushes any branch. The script runs with `set -e`, so a failed `pages` push stops it before snapshots and the drift report run. `git-auto-sync.py` is no longer in the daily run, so `pages` only moves because this script moves it. The `snapshots` branch uses the same trick: temporary worktree, one commit, one push.

One thing depends on this: the worktree has to be gone before anything else tries to check out `pages` in the main folder. Git won't let one branch be checked out in two places. The trap is what guarantees that. If it were ever skipped or broken, the next attempt would fail with "already checked out elsewhere."

### `git-auto-sync.py`

I keep it for my Obsidian notes, a repo that doesn't need PR protection; nothing else relies on it. It is not used on `/opt/rabbit-hole` or `/opt/stacks`, where `main` is protected and changes go through PRs. `backup-scripts-git.sh` doesn't call it either: that script pushes the `snapshots` and `pages` branches itself. Run it as `git-auto-sync.py /path/to/repo "Label"`.

- Takes `.git/sync.lock` (`fcntl` on Linux, `msvcrt` on Windows) and skips the run if it's busy.
- Runs `git add .`, commits as "AutoSync Bot", and syncs **every local branch**. The checked-out branch is pulled with rebase and pushed in place. Every other branch is fast-forwarded, pushed or rebased in a throwaway worktree, so the live folder is never switched.
- Refuses to commit during an unfinished rebase or merge, on a detached HEAD, on a branch other than the expected one (`AUTOSYNC_BRANCH`, else `origin/HEAD`, else `main` or `master`), or if more than `AUTOSYNC_MAX_DELETIONS` (3) tracked files would be deleted.
- Alarm-once state is in `.git/autosync-alarm.json`: the first occurrence of a problem exits 1, repeats exit 0, and a different problem alarms again.

It commits everything and pushes the checked-out branch, so on a repo whose `main` is protected the push is rejected and the commit stays on local `main`. That is why it stays off protected repos.

## CI rules

The repos `homelab-blueprint`, `ctrl-s-master`, and `server-docker-backup` are protected by GitHub Actions, built with strict supply-chain and branch-protection rules.

### Why PR checks have no `paths` filter
When a branch protection rule marks a check (like `pytest` or `shellcheck`) as **Required**, GitHub blocks the merge button until that exact check reports a status.
* **The problem:** if a workflow has `paths: ['**.py']` and a PR only edits `README.md`, GitHub skips the workflow. It never reports, so the PR sits forever at `Waiting for status to be reported (Expected)`.
* **Rule:** workflows for required checks must run on `pull_request` **without** path filters, so they always report a pass, even on docs-only changes. (Targeted workflows like `terraform.yml` do use path filters because they only care about infrastructure files.)
* **Gotcha:** a newly required check only applies to PRs opened after its workflow exists. Open PRs sit on `Expected` until they get a new event (rebase, update branch, or close and reopen).

### Pin third-party Actions to full commit SHAs
Third-party Actions (like `aquasecurity/trivy-action`) use an unchangeable **40-character commit SHA**, not a tag like `@v0.36.0` that can be moved:
```yaml
uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25 # v0.36.0
```

### Compose validation needs a fake `.env`
`docker compose config -q` refuses to render a file when a `${VAR}` has no value, and real `.env` files are (rightly) not in git. So CI copies each stack's `.env.example` to `.env`, validates, then deletes it. This proves the syntax and schema are fine. It does not prove the images exist or the stack starts. A stack also fails validation if `.env.example` leaves a *required* value blank. Give such variables a default (`${PORT:-8080}`) or a sample value.

### A broken Renovate config fails silently, so CI validates it
If `renovate.json` (or a preset it extends) is invalid, hosted Renovate aborts at the init phase and processes nothing. Open PRs stay green and untouched, and their body keeps saying `Automerge: Enabled` from the last good run. The only signal is an `Action Required: Fix Renovate Configuration` issue and the Mend job log (`config-validation`, exit code 5).
* **Rule:** `renovate-config-validator` runs on every PR (no `paths` filter, see the first rule) and is a required check. It covers `renovate.json` and `renovate-feed/n8n-stable.json`.
* **Rule order:** in `packageRules`, later rules win. The never-automerge list must stay after the automerge rule.
* **Matching:** `matchPackageNames` matches the *image name*, not the stack, so `**/uptime-kuma` does not block `tecnativa/docker-socket-proxy` in that stack.
* **Debugging:** automerge looks wrong? Open the Mend job log first, before the PR body.

## Renovate: what automerges, and the `manual-merge` ping

The config is `renovate.json` in the stacks repo (`server-docker-backup`), and Renovate runs as the Mend Community app.

### What automerges

| Update | Automerges |
|---|---|
| Docker digest (same tag rebuilt), any service except Scrutiny | Yes |
| Docker patch, not on the never-automerge list and not from `ghcr.io` or `lscr.io` | Yes |
| Docker patch from `ghcr.io` or `lscr.io` (no soak time) | No |
| Docker minor or major, any service | No |
| Patch, minor or major of a service on the never-automerge list | No |
| Any Scrutiny update, digests included (privileged, moving tag) | No |
| GitHub Actions update, digest pins included | No |
| Postgres major | No, and no PR opens until I approve it in the dependency dashboard |

Automerge still waits for green checks and the window (after 7am and before 11pm, Cairo time). A release also has to be old enough first: 3 days, 7 for majors, none for Docker digests.

The never-automerge list is one rule in `renovate.json`, the single source of truth. It holds databases and datastores (Redis and Valkey included), Nextcloud, Paperless-ngx, Jellyfin, n8n, Pocket ID, Uptime Kuma and RomM (stateful: a migration a revert won't undo), plus Pi-hole, Nginx Proxy Manager and Tinyauth (a bad update takes DNS, every proxied service or my logins down with it). The `ghcr.io`/`lscr.io` patch rule and the Scrutiny rule are separate. A service goes on it when a bad update would hurt more than a revert can fix. After adding one, check that its next PR carries the label, because a name pattern that matches nothing fails silently (see **Matching** above).

### The `manual-merge` ping

Every "No" row above gets the `manual-merge` label through `addLabels`. Labels accumulate, so unlike `automerge` the order of those rules doesn't matter. The `Notify manual-merge PRs` workflow runs on `pull_request: labeled`, only for that label, and sends the PR title and link to Telegram with the same bot the deployer uses. It needs the repo secrets `TELEGRAM_GIT_DANTE_BOT_TOKEN` and `TELEGRAM_CHAT_ID`.

- **It fires on the label event and nothing else.** A PR that already has the label doesn't ping, and neither does a rebase or a Renovate run. To test it, remove the label from a PR and add it back by hand.
- **`labeled`, not `opened`.** Renovate adds labels after it creates the PR, so an `opened` trigger would run before the label exists.
- **Renovate has to add the label as itself.** The Mend app does. Labels added with the Actions `GITHUB_TOKEN` never trigger workflows.
- **The PR title is untrusted text.** It goes in through `env`, never inline in the script. The workflow has `permissions: {}` and uses `pull_request`, never `pull_request_target`.
- **Never make it a required check.** It only runs on `labeled`, so most PRs would never report and would sit on `Expected` (see the no-`paths` rule above).
- **Two things don't ping.** A Postgres major opens no PR until I approve it in the dashboard. Automerged patches and digests are silent too; the deployer's Telegram messages tell me when they go live.

## Terraform

The settings for the three repos (`homelab-blueprint`, `ctrl-s-master`, `server-docker-backup`) are managed with Terraform/OpenTofu, so all three follow the same standards and drift gets caught.

### One control repo
Instead of spreading Terraform across every repo, everything lives in `homelab-blueprint/terraform/`:
* **Split of jobs:** each app repo holds its own code and CI. The control repo manages repo-level rules: visibility, topics, merge policy, issue tracking, security alerts.
* **Reusable module:** repos are declared through one local module (`modules/github_repo`) with a firm baseline: `delete_branch_on_merge = true`, `allow_merge_commit = false` (squash merges only), and Dependabot vulnerability alerts on by default.

### State stored in Backblaze B2 (S3-compatible)
So state isn't lost with one machine and CI runners can check changes, Terraform state lives in an encrypted Backblaze B2 bucket using the built-in `s3` backend.
* **Chicken-and-egg rule:** Terraform can't store state in a bucket it manages. I created the state bucket (`gravi-ctrl-tf-state`) by hand once in the provider console, with default server-side encryption (`SSE-B2`) and private access.
* **Flags needed because it isn't real AWS:**
  * `endpoints = { s3 = "https://..." }`: must include the `https://` part.
  * `use_path_style = true`: uses `https://endpoint/bucket` paths instead of subdomains, avoiding TLS wildcard certificate mismatches.
  * `skip_credentials_validation`, `skip_region_validation`, `skip_metadata_api_check`, `skip_requesting_account_id`: turns off AWS STS checks, the EC2 metadata lookup (`169.254.169.254`), and AWS account ID lookups.
  * `region = "us-east-1"`: a dummy value that satisfies the Go SDK's validation while the region checks are skipped.

### Protection against accidents, and the `null` trap
* **Delete lock:** in `modules/github_repo/main.tf`, the main repo resource has `lifecycle { prevent_destroy = true }`. Even a typo or a stray run that tries to remove a repo stops before any delete call is sent.
* **The `null` trap:** in Terraform, leaving out an optional setting or setting it to `null` means "make the remote value empty." When adopting existing repos with `terraform import`, I must pass current values (like `description` or `homepage_url`) into the module call, or Terraform will plan to wipe them (`~ attribute = "..." => null`).

### Terraform changes go through PRs
Terraform is never applied from my workstation:
1. Pushing a branch and opening a PR against `main` triggers `.github/workflows/terraform.yml`.
2. The workflow checks formatting (`terraform fmt -check`), connects to the Backblaze state, and runs `terraform plan -no-color`.
3. A bot posts the full plan, in an expandable comment, on the PR (via `actions/github-script`).
4. A reviewer checks the planned changes in the PR. Merging to `main` runs `terraform apply -auto-approve` on the runner, so real infrastructure always matches git history.

### Gotchas

- Race during resource replacement (`422 Name already exists`)? Renaming an unmanaged or moved resource runs `create` and `destroy` at the same time. Run `terraform import` for existing cloud assets before applying changes.
- Zsh says `no matches found` on Terraform addresses? Wrap addresses with square brackets (`module.foo.resource["key"]`) in single quotes so the shell doesn't treat them as a pattern.