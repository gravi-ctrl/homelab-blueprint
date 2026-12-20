# Telegram Remote Command Bot - TG-Vergil

A Python bot that runs server commands via Telegram. Commands are defined entirely in `.env` — no code edits needed to add or remove them.

## How It Works

1. On startup, the bot reads every `CMD_`-prefixed variable from `.env`
2. Each one becomes a Telegram `/command` (e.g. `CMD_backup` → `/backup`)
3. When triggered, it runs the command and replies with the output
   * **Optional Muting:** If `MUTE_<COMMAND>="true"` is set in `.env`, a successful run only shows a short confirmation instead of the raw logs. Failures still show the output. Useful for scripts that already handle their own notifications.
4. If output exceeds 4000 characters, it sends a `.txt` log file instead
5. Only `TELEGRAM_CHAT_ID` can execute commands — all others are silently ignored

### Safeguards

* **Timeout:** every command is killed if it runs too long (default 600s, set globally with `VERGIL_TIMEOUT` or per command with `TIMEOUT_<COMMAND>`, in seconds).
* **Non-blocking:** commands run asynchronously and updates are handled concurrently, so a slow command never blocks the others (e.g. `/health` still answers while `/deploy` runs).
* **No double runs:** triggering a command that is already running replies "already running" instead of starting a second copy.
* **Token isolation:** `TELEGRAM_VERGIL_BOT_TOKEN` is removed from the environment passed to the scripts you run. All other `.env` variables are still inherited.
* **Arguments:** words typed after a command are ignored unless `ARGS_<COMMAND>="true"` is set. With it, `/pause 10` appends `10` to the command in `CMD_pause`. Scripts that accept arguments should validate them.

Variable names are case-insensitive: `TIMEOUT_deploy`, `TIMEOUT_DEPLOY` and `Timeout_Deploy` all apply to `/deploy`. This covers the `CMD_`, `MUTE_`, `ARGS_` and `TIMEOUT_` prefixes and the command name after them. Don't define the same setting twice with different casing, because only one of them will be used.

## Installation

The service runs the bot with `/opt/venv/bin/python3`, so that virtual environment must exist.

### 1. Install Dependencies
```bash
/opt/venv/bin/pip install python-telegram-bot python-dotenv
```

### 2. Configure
```bash
cp .env.example .env
nano .env
```

Add commands using the `CMD_` prefix:
```ini
TELEGRAM_VERGIL_BOT_TOKEN=your-token
TELEGRAM_CHAT_ID=your-telegram-id

CMD_backup="bash /home/user/scripts/backup.sh"
TIMEOUT_BACKUP="1800"
CMD_ping="ping -c 3 google.com"
MUTE_ping="true"
CMD_pause="/home/user/scripts/pihole-toggle.sh pause"
ARGS_PAUSE="true"

# Optional: default timeout for all commands, in seconds (600 if unset)
VERGIL_TIMEOUT="600"
```

Commands run without a shell, so `~`, `$VARS`, pipes and redirects are not interpreted. Use full paths, or wrap the command in `bash -c '...'`.

### 3. Install & Start
```bash
/opt/venv/bin/python3 vergil.py --install
```

This installs a systemd service (`tg-vergil`), enables and starts it, then exits. From that point it runs automatically on boot.

You should see:
```
Installing tg-vergil service...
✅ Service installed and started as user: <user>
   Verify: sudo journalctl -u tg-vergil.service -f
```

## Testing & Debugging

To test new commands, view console logs or troubleshoot errors, run the bot in the foreground. Stop the service first, as two copies polling with the same token will conflict.

```bash
sudo systemctl stop tg-vergil
/opt/venv/bin/python3 vergil.py
```
*The bot registers your `.env` commands and confirms it is running in the foreground. Errors and print statements go directly to your terminal.*

When you're done, press Ctrl+C and start the service again with `sudo systemctl start tg-vergil`.

## Adding New Commands

1. Edit `.env` and add a new `CMD_` line. Optionally add `MUTE_` to silence success logs, `TIMEOUT_` for long-running commands, or `ARGS_` to accept input
2. Restart: `sudo systemctl restart tg-vergil`

That's it — the new `/command` is live.

## Managing the Service

```bash
# Status
sudo systemctl status tg-vergil

# Stop
sudo systemctl stop tg-vergil

# Start
sudo systemctl start tg-vergil

# Logs
sudo journalctl -u tg-vergil -f

# Restart after .env changes
sudo systemctl restart tg-vergil
```
