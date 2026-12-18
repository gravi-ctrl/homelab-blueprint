# `oracle`: terminal AI help

`oracle` is my terminal assistant, built on Google Gemini. It does one-off questions, piped input, git writing (commits, PRs, changelogs), container and service diagnosis, code review, command generation, read-only investigations and host health checks, all without leaving the shell. Its script header lists the commands. This section is about the rules that keep it safe to run on the server.

### Secrets are scrubbed before anything is sent

Sending logs or configs to a cloud API could leak real credentials, so every piece of collected text goes through `clean_piped_text()` first. It works in memory, before the HTTP request exists. It is best effort: it catches what it recognizes, and I treat it as a safety net, not a guarantee.

It masks in four ways:
* **Known formats.** Prefixed tokens (Gemini, Groq, GitHub, GitLab, AWS, Slack, Stripe, npm, PyPI, Telegram and more), JWTs, private keys and certificates (including keys cut off by `--tail`), and password hashes (including htpasswd `apr1`), and WireGuard preshared keys.
* **Network and CLI patterns.** `Authorization` headers, cookies, `scheme://user:pass@host` URLs, and flags like `--password x`, `mysql -pSECRET` and `curl -u`.
* **Assignments.** `PASSWORD=x`, `"api_key": "x"`, `token: x`, PHP-style `'secret' => 'x'` and `<password>x</password>`. Unquoted values are masked to the end, even if they contain `;`, `,` or `&`. A `${VAR}` reference is left visible, because it shows where the secret comes from. Words like `expired` or `denied` after `token:` are kept on purpose, because they are the clue, not the secret.
* **By value.** At startup, `oracle` reads every `.env` entry whose name looks secret (`PASSWORD`, `TOKEN`, `KEY`, `DBPASS`, a trailing `_API` and similar) and masks that exact value wherever it shows up, whatever the surrounding format. It also masks the common re-encodings of each value (percent-encoded, base64, JSON-escaped), so a password inside a URL or an auth header doesn't get through. Values shorter than 8 characters are skipped. Besides `/opt/rabbit-hole/.env`, `ORACLE_ENV_GLOB` (comma-separated globs, e.g. `/opt/stacks/*/.env`) adds the stacks' and scripts' `.env` files. They are read only for masking, never loaded into oracle's own environment, and a pattern that matches nothing, or an unreadable file, prints a warning. The `.env` parser follows Compose rules: a `#` inside a value is part of the value, and only ` #` starts a comment. `ORACLE_MASK_ENV` (comma-separated variable names) adds more, for values whose name gives nothing away, like a health-check URL where the path is the secret.

It runs on stdin, attached files, git diffs and commit logs, container and unit facts, linter output, the output and command line of `oracle run`, agent command output, digest evidence, the context file, and the messages I type in chat (including `/paste`). Masking happens *before* any cut to a shorter length, so a cut can't split a secret in half and hide it from the patterns.

**Known limit:** short questions, hints and requests typed on the command line (`oracle "…"`, `do`, `agent`, `commit`, `logs <name> "…"`) are not scrubbed. Chat messages, `/paste`, pipes and files are. Secrets that never passed through a loaded `.env` (credentials an app generates and stores itself, such as Nextcloud's `config.php`) are caught only by the patterns above, so I don't pipe or attach those files.

**Checking coverage.** The comments in `oracle.py` hold a snippet that lists the `.env` variables that are *not* masked by value (names only, never values). I rerun it after adding a stack or variable, or after changing `ORACLE_ENV_GLOB`.

### Fallback when a model is busy or rate-limited

On the free tier, any model can answer `429` (per-model quota), `404` (not available to my key) or `5xx` (Google capacity spike). `api_request()` handles that for every call, streaming or not:

* **What triggers a switch:** HTTP 429, 404, 500, 502, 503, 504, and connection errors.
* **The order:** the model I asked for, then `GEMINI_MODEL` (the default), then `LITE_CASCADE`: `gemini-flash-lite-latest`, `gemini-3.5-flash-lite`, `gemini-3.1-flash-lite`. Duplicates are skipped.
* **Defaults:** the default model is `gemini-flash-lite-latest`. `--deep` uses `GEMINI_DEEP_MODEL` (default `gemini-flash-latest`), and if that one is limited it drops down the lite chain.
* **Why per model:** free-tier quota is per model, so another model usually still works. A switch is announced on stderr, so I always know which model answered.
* **Other errors** (401, 400 and so on) stop immediately and print the API's message, because another model won't fix them.

### Bad and huge input

* **Broken logs:** a crashed container can output bytes that aren't valid UTF-8, and a plain read would crash with `UnicodeDecodeError`. `oracle` reads stdin as bytes and decodes with `errors='replace'`, so messy logs never break it.
* **Empty pipes:** if a service has no logs (`cat /dev/null | oracle`), `oracle` sees empty input with no question and no attachment, prints a short notice and exits 0.
* **Log view:** when input looks like a log, it is rewritten into a compact, numbered view. A message seen more than 4 times collapses into one line with a count and the last line number (`[x37 similar; last at line 912]`). Timestamps, UUIDs, hex and long numbers are ignored when comparing, so repeats with different timestamps still collapse. Short numbers (ports, exit codes) stay distinct.
* **Trimming:** if the view is still too big, it keeps the first 20 lines (startup), the first errors with context (usually the root cause), later errors with thin context, and the end of the log (how it ended). Line numbers always refer to the *original* log, so "line 312" means the same thing to me and to the model.
* **Budget:** total input is capped at 200,000 characters and shared across stdin and all attachments.

### `oracle do`: one command, tiered confirmation

`oracle do "…"` turns plain English into exactly one command, with an explanation and a risk label. The model's label is only a starting point. A second check, regex tables in `oracle.py`, classifies the command on its own, and the higher of the two wins:

| Level | What happens |
|---|---|
| **safe** | Runs after `y`. |
| **caution** (sudo, `mv`/`cp`, `sed -i`, chmod/chown, restarts, installs, git state changes) | Same prompt, with the reason shown. |
| **destructive** (deletes, `>` overwrite, `docker rm`/`prune`, `git reset --hard`, force-push, `terraform destroy`, reboot, firewall flush, `curl \| sh` and so on) | I must type a random code word (like `maple42`) before it runs. |
| **blocked** (recursive delete of system or home dirs, writes to disk devices, `mkfs`, fork bombs) | `oracle` refuses to run it. I can edit it into something safer, or run it myself. |

A typed code word beats `y` on purpose: the destructive prompt can't be passed by muscle memory. If I edit a command, it is re-classified from scratch, so editing can't sneak past the checks. With `-p` or without a TTY, `oracle do` only prints the command and never runs it.

### `oracle agent`: read-only by construction

`oracle agent "…"` lets the model investigate by *requesting* commands. It can't run anything itself. Every request passes through these gates:

* **One plain command, no shell.** The command is split into arguments and executed directly. Unquoted `; & | < >` and multi-line input are rejected. Quoted punctuation is treated as data, so `grep 'a\|b'` and Docker `--format` templates work except ones that read Env. Since no shell is involved, globs are never expanded.
* **Allowlist.** Only commands in `READONLY_RULES` run: `docker ps/logs/inspect/stats/…`, `systemctl status/list-*`, `journalctl`, `git status/log/diff/show`, `df`, `free`, `ls`, `cat`, `grep` and similar. Anything else, including `sudo`, is "not on the read-only allowlist".
* **Dangerous flags are forbidden** per command: `-f/--follow` (would hang), `journalctl --vacuum-*`, `dmesg --clear`, `date --set`.
* **Families that look harmless but can change state** have their own checks: `ip` is limited to inspection (`addr`, `route`, `link`, `neigh`, `rule`), and `git branch` to listing.
* **No secret files.** Any argument that looks like  `.env`, `.ssh`, `*.pem`, `*.key`, `*.age`, `shadow`, `config.php`, `.htpasswd`, `.pgpass`, `.my.cnf`, `.npmrc`, `.pypirc`, `acme.json`, `wg*.conf`, `/proc/<pid>/environ` and similar is refused. `.env.example`, `.sample`, `.template` and `.dist` are allowed.
* **No recursive grep.** `grep -r`, `-R` and `--recursive` are refused. They can read secret files they never name, so the path check above wouldn't see them.
* **`docker inspect` hides environment values.** Every `NAME=value` entry in its output becomes `NAME=[REDACTED]` before the normal scrubbing, and `--format` templates that read `Env` are refused.
* **Human approval for each command:** `y`, `n`, `a` (always, for that command prefix, this session only) or `q`. Without a TTY, every command is denied.
* **Bounded:** `docker logs`, `journalctl` and `docker stats` get tail or no-stream limits added if I didn't set them. Output is redacted and capped at 12,000 characters, and commands time out after 20 s.
* **Step budget:** 8 commands by default (`--steps`, max 20). Blocked and declined requests count too, so the model can't loop on forbidden commands. When the budget runs out, it must write its report from what it has.

The model is also told to separate observed facts from hypotheses, to say "not checked" rather than "no errors", and to finish with `UNDETERMINED` when the evidence doesn't point anywhere. It can propose fixes, but it can't make changes.

### `oracle digest`: checks first, AI only explains

`digest` is built to be wrapped by [cron-guard](./cron-and-alerts.md). The checks are plain code. The AI never decides *whether* something is wrong, only explains what the checks found.

* **What it checks:** containers (restarting, unhealthy, exited non-zero, OOM-killed, restart count up since the last run), disk usage and inodes (`--disk-warn`, default 85%), low memory, failed systemd units, and the journal (kernel OOM kills, one error repeated many times). Lower-severity items are printed as notes and never trigger an alert. `--ignore NAME` skips a container or unit.
* **Exit codes:** `0` healthy, `1` problems found, `2` blind: every check had to be skipped, so nothing was actually checked. A blind digest must never look healthy.
* **Output order matters.** cron-guard forwards only the *last* lines of output. So the headline comes first, then the raw results, then the AI briefing last, so the briefing is what lands in Telegram.
* **Repeat-friendly:** the briefing is cached for 6 hours, keyed on the set of problems (numbers like `91%` → `92%` are ignored). The wording is constant and only digits change between a fresh and a reused briefing. Since cron-guard's fingerprint ignores digits, a still-failing digest looks like the *same* failure and doesn't re-alert every run.
* **State** lives in `~/.oracle/digest_state.json`: restart counters and the journal baseline. After a run, the journal window is "since the last run", capped at 24 h, so a fixed problem stops alerting on the next run instead of lingering for a day. A manual `--since` never moves that baseline, so a quick check can't make the next scheduled run skip things. If the state file can't be read or written, the digest still runs (it just can't say "restarted since last run"). `--no-state` starts fresh and `--no-ai` skips the briefing.

### Optional context file

`~/.oracle/context.md` (override with `ORACLE_CONTEXT`) holds a few lines about my setup: stacks, proxy, backups, tools, and what I want or don't want suggested. `oracle context init|edit|show|path` manages it.

* It is sent with **every** request, so no secrets belong in it. It is also run through the scrubber, as a safety net.
* It is created with mode `600`, capped at 8,000 characters, and ignored while it's still the untouched template (no wasted tokens).
* `--no-context` turns it off for one run.

### Usage notes

- Piping Docker logs? Use `docker logs X 2>&1 | oracle`, or `oracle logs X`.
- After adding a stack or a `.env`, check `ORACLE_ENV_GLOB` covers it and rerun the audit snippet in `oracle.py`.
