#!/usr/bin/env bash
# @DESCRIPTION: Registers chat-scoped command menus for the Dante and Vergil Telegram bots via the Telegram Bot API.
# @FREQUENCY: On Demand
# @USES_ENV: TELEGRAM_DANTE_BOT_TOKEN, TELEGRAM_VERGIL_BOT_TOKEN, TELEGRAM_CHAT_ID
# @CAPABILITIES:
#   • Validates required .env entries before proceeding
#   • Builds JSON payload mapping each non‑empty line to command and description with chat scope
#   • Posts payload to Telegram setMyCommands endpoint using curl with strict error handling
#   • Updates either specified bot or both based on optional positional argument
#   • Restricts command registration to a specific chat by including chat_id in payload scope
#   • Outputs bot name to console before sending commands for clear feedback


# Usage: ./set-bot-commands.sh [dante|vergil]   (no argument = both)

set -euo pipefail
cd "$(dirname "$0")"

# --- Edit commands here: one "command|description" per line ---

DANTE_COMMANDS='
ping|Ping
tv|Request a TV Series
movie|Request a Movie
wifi_on|Turn Guest Wi-Fi ON
wifi_off|Turn Guest Wi-Fi OFF
rss_n8n|Add a new node with the new RSS Feed inside n8n
magnet|Paste magnet link for qBittorrent
http|Paste direct link for JDownloader
upload|Upload a picture/pdf to Paperless
voice|Send voice note to Nextcloud for Gemini
find|Search Nextcloud for the notes done by Gemini
'

VERGIL_COMMANDS='
disable|Disable Pi-hole + time in mins
enable|Enable Pi-hole blocking
deploy|Deploy stack updates now (respects hold)
hold|Pause gitops-deploy + time in mins
resume|Removes the hold and resumes gitops-deploy
stats|View real-time CPU and RAM usage per container
errors|View the latest failed cron job alerts
'

# --------------------------------------------------------------

env_get() {
    local value
    value=$(grep -m1 "^$1=" .env | cut -d= -f2- | tr -d "\"'\r") || true
    [[ -n $value ]] || { echo "Missing $1 in .env" >&2; return 1; }
    printf '%s' "$value"
}

set_commands() {
    local name=$1 token_var=$2 commands=$3 token payload
    token=$(env_get "$token_var")

    payload=$(jq -Rn --argjson chat_id "$chat_id" '{
        commands: [inputs | select(length > 0) | split("|")
                   | {command: .[0], description: .[1]}],
        scope: {type: "chat", chat_id: $chat_id}
    }' <<<"$commands")

    printf '%s: ' "$name"
    # URL goes through stdin so the token doesn't show up in ps
    curl -fsS -K - -H 'Content-Type: application/json' -d "$payload" <<CFG
url = "https://api.telegram.org/bot${token}/setMyCommands"
CFG
    echo
}

target=${1:-all}
case $target in
    all|dante|vergil) ;;
    *) echo "Usage: $0 [dante|vergil]" >&2; exit 1 ;;
esac

chat_id=$(env_get TELEGRAM_CHAT_ID)

if [[ $target == all || $target == dante ]]; then
    set_commands dante TELEGRAM_DANTE_BOT_TOKEN "$DANTE_COMMANDS"
fi
if [[ $target == all || $target == vergil ]]; then
    set_commands vergil TELEGRAM_VERGIL_BOT_TOKEN "$VERGIL_COMMANDS"
fi
