# Cron and alerts

## `cron-guard` modes

`--mode fail` (default), `success`, `all` or `mute`. `--timeout N` kills the whole process tree. A full log is kept only when an alert is sent and the output is large.

`mute` never sends anything. It gives the dashboard a clean job name and writes `status/<job>_<hash>.json` (last run, exit code, duration, timed out). Nothing reads that file; it's how I check by hand that a silent job ran.

## Repeated failures

`--repeat-after 6h` silences the *same* failure until that time passes, then sends one reminder. A different failure alerts at once. `--recovery` adds one message on the first success.

- "Same" means exit code, timeout flag and the last 15 lines, ignoring digits, long hex IDs and colour codes. Errors differing only by a number count as the same.
- State lives in `state/`. It fails open: unreadable state or failed delivery means the next failure alerts.

Why not "alert once until it succeeds"? A new, different failure would go unseen.

For a job that must quiet itself on one specific stuck state, use a pause file as the [deployer](./deploys.md) does.

## Cron ORs day-of-month and day-of-week

```
0 2 8-14,22-28 * * [ "$(date +\%u)" = 5 ] && cron-guard --mode fail "ctrl_s_master" "$CTRL_DIR/run.sh"
```

This should run on the 2nd and 4th Friday of the month. The obvious way, `0 2 8-14,22-28 * 5 ...`, doesn't work. When both day-of-month and day-of-week are set, cron runs the job if *either* matches, not both. That version would fire on days 8–14 and 22–28, *plus* every Friday.

The fix is to leave day-of-week as `*` so cron only filters by date, then check the weekday inside the command with `date +%u` and `&&`. That gives a true "and."

`homelab_dash.py` has a regex that spots the `date +\%[uwaA] ... &&` pattern and shows it as something readable ("2nd and 4th Friday") instead of raw cron text. It isn't tied to this one line, so any future odd schedule written this way gets the same treatment.

## `cert-manager.sh` installs its own cron line

`user_crontab.txt` wraps it in `cron-guard`, but `cmd_setup_cron()` installs an unwrapped line. That is a deliberate fallback for running the script on its own.
