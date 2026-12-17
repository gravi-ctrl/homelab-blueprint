# `doc-injector`

Keeps each script's `# @CAPABILITIES:` header true. The dashboard builder reads those headers.

## Run it on the dev machine, never the server

It used to run in the 5 AM backup. Rewriting a running Bash script shifts the byte positions Bash is reading, and it left uncommitted edits on `main`. The script does not enforce this rule. `--auto` commits locally, so those commits still need a PR.

## How it decides what to do

- **Has a header:** diffs the code against the last verified or header-editing commit. No code change means no model call. Otherwise the model proposes only edits the diff justifies.
- **No header:** drafts one, checks each claim against quoted code, then has a second pass review it.
- Changes need at least two verified bullets. Oversized diffs and truncated scripts are flagged, not guessed.
- State (commit and code fingerprint per script) is in `~/.cache/doc-injector.json`. It processes itself like any other script.

## Commands

`--check` (no model), `--dry-run`, `--force` (regenerate), `--auto` (unattended, clean files only). `--help` lists the rest.
