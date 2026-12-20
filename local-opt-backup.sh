#!/bin/bash
# @DESCRIPTION: Backs up Docker stacks, `~/scripts`, `~/ctrl_s_master`, `~/.ssh`, /etc/ssh, var/lib/tailscale, and $HOME/.local/share/mkcert to an age-encrypted tar.zst archive
# @USES_ENV: BACKUP_DIR, STACKS_DIR, AGE_RECIPIENTS, KUMA_HC_URL, CTRL_DIR, OFFSITE_BACKUP_TARGET, OFFSITE_KEEP_DAYS, OFFSITE_MIN_COPIES, TELEGRAM_DANTE_BOT_TOKEN, TELEGRAM_CHAT_ID, HOME_DIR
# @CAPABILITIES:
#   • Creates a single, age‑encrypted archive of Docker stacks, user scripts, SSH keys, and system configs for secure off‑site storage.
#   • Encrypts to public recipients only; the backup's private key never lives on the server.
#   • Verifies every archive end-to-end by decrypting it with a one-time, memory-only key that is discarded after the run.
#   • Refuses to run unless the recipients file is tracked in git, matches origin/main, and holds only post-quantum keys.
#   • Checks the encrypted header (post-quantum, expected recipient count) without needing any private key.
#   • Gracefully stops and masks Docker before snapshotting, then automatically restores services to avoid data corruption.
#   • Guarantees only one backup runs at a time with a lockfile, preventing race conditions and resource contention.
#   • Dispatches to a background systemd unit when run interactively, allowing SSH sessions to close without interrupting the backup.
#   • Sends periodic heartbeats to a health‑check endpoint, keeping the job alive during long operations and alerting on failure.
#   • Issues a Telegram warning five minutes before stopping Docker for scheduled runs, keeping operators informed.
#   • Installs missing zstd automatically; age must be pre‑installed manually via bootstrap.sh.
#   • Prunes offsite archives older than a configurable period, always keeping a minimum number of recent copies.
#   • Restores previously‑running Docker stacks if the backup aborts after stopping them.
#   • Alerts via Telegram when offsite sync is skipped or fails, preserving the local backup.
#   • Sends a Telegram warning if containers stay unhealthy after backup completes.
#   • Ensures the running‑stacks directory is owned by the backup user so recovery can delete it
#   • Verifies the decrypted archive includes every configured backup path, aborting on missing items
#   • Continues backup even if rclone listremotes fails, preventing premature abort
#   • Requires a non‑empty exclude file, aborts if missing or too small, and warns on stale patterns.
#   • Logs a critical error and keeps the rescue timer armed when Docker is unavailable during cleanup.
#   • Requires a non‑empty HOME_DIR env var; aborts if missing or not a directory
# ==============================================================================
# RESTORE (manual, without bootstrap.sh):
#   1. Stop Docker:         sudo systemctl stop docker
#   2. Enter the key:       read -rs -p "Key: " KEY; echo     (paste from the password manager, hidden, never on disk)
#   3. Decrypt & Extract:   age -d -i <(printf '%s\n' "$KEY") docker-stacks-DATE.tar.zst.age | sudo tar --zstd --same-owner --numeric-owner --transform="s,^home/[^/]\+,${HOME#/}," -xf - -C /
#   4. Forget the key:      unset KEY
#   5. Restart SSH:         sudo systemctl restart ssh
#   6. Restart Docker:      sudo systemctl start docker ==============================================================================

set -euo pipefail
shopt -s nullglob

[[ $EUID -ne 0 ]] && { echo "❌ ERROR: This script must be run as root (or via sudo)." >&2; exit 1; }

# --- .ENV ---
if [ -f "/opt/rabbit-hole/.env" ]; then
    source "/opt/rabbit-hole/.env"
else
    echo "❌ .env file not found in /opt/rabbit-hole"
    exit 1
fi

# --- INTERACTIVITY CHECK ---
# If running manually, switch to SystemD background service.
if [ -t 0 ]; then
    echo "⚠️  Interactive session detected. Switching to background SystemD service..."

    if command -v systemd-run &> /dev/null; then
        UNIT_NAME="docker-backup-manual"

        # Clean up any previous failed run
        systemctl reset-failed "$UNIT_NAME" 2>/dev/null || true

        systemd-run --unit="$UNIT_NAME" -p TimeoutStopSec=15min \
                    --setenv=BACKUP_MANUAL=1 \
                    --quiet \
                    --collect \
                    "$(realpath "${BASH_SOURCE[0]}")"

        echo "✅ Backup dispatched to background. You may safely disconnect."
        echo ""
        echo "📝 Follow live logs:        journalctl -u $UNIT_NAME -f"
        echo "📜 View last run:           journalctl -u $UNIT_NAME --since today"
        echo "📆 View previous Thursday:  journalctl -u $UNIT_NAME --since \"last Thursday\""
        echo "🔍 Check status:            systemctl status $UNIT_NAME"
        echo "🛑 Stop backup:             sudo systemctl stop $UNIT_NAME"
        exit 0
    else
        echo "❌ systemd-run not found. Proceeding in foreground (Do not close SSH)."
        sleep 3
    fi
fi

# Same source of truth as HOME_DIR in .env
BACKUP_USER=$(stat -L -c '%U' /opt/rabbit-hole)
[[ -d "${HOME_DIR:-}" ]] || { echo "❌ HOME_DIR is missing or not a directory"; exit 1; }
export HOME="$HOME_DIR"   # rclone config and $HOME excludes need this

LOCKFILE="/tmp/local-opt-backup.lock"
DATE=$(date +%F)
DOCKER_FILENAME="docker-stacks-$DATE.tar.zst.age"
RUNNING_STACKS_FILE="/var/lib/local-opt-backup/running-stacks.list"

# --- PREVENT CONCURRENT RUNS ---
exec 9>"$LOCKFILE"
if ! flock -n 9; then
    echo "⚠️  Backup already running. Exiting."
    exit 0
fi
echo $$ > "$LOCKFILE"

# --- CONFIGURATION ---
if [ -z "${KUMA_HC_URL:-}" ] || [ -z "${AGE_RECIPIENTS:-}" ] || [ -z "${STACKS_DIR:-}" ] || [ -z "${BACKUP_DIR:-}" ] || [ -z "${CTRL_DIR:-}" ]; then
    echo "❌ Missing configuration in .env"
    exit 1
fi

# --- EXCLUDES ---
EXCLUDE_FILE="$(dirname "$(realpath "${BASH_SOURCE[0]}")")/local-opt-backup.exclude"

clean_excludes() {
    sed -E \
        -e 's/[[:space:]]+#.*$//' \
        -e 's/^[[:space:]]+//; s/[[:space:]]+$//' \
        -e "s|^\\\$HOME/|$HOME/|" \
        -e '/^#/d; /^$/d' \
        "$EXCLUDE_FILE"
}

# tar runs with -C /, so member names have no leading slash
build_excludes() { clean_excludes | sed 's|^/||'; }

check_excludes() {
    local pat
    while IFS= read -r pat; do
        compgen -G "$pat" >/dev/null || echo "  ⚠️ stale exclude (matches nothing): $pat"
    done < <(clean_excludes | grep '^/')
    return 0
}

[ -f "$EXCLUDE_FILE" ] || { echo "❌ Exclude file missing: $EXCLUDE_FILE"; exit 1; }
[ "$(build_excludes | wc -l)" -ge 10 ] || { echo "❌ Exclude file looks empty/truncated"; exit 1; }
check_excludes

# Install dependencies if missing
if ! command -v zstd &> /dev/null; then
    apt-get update && apt-get install -y zstd
fi

for tool in age age-keygen age-inspect; do
    if ! command -v "$tool" &> /dev/null; then
        echo "❌ Error: $tool is not installed." >&2
        echo "   age must be installed manually via bootstrap.sh." >&2
        echo "   Please run: /opt/rabbit-hole/run_once/bootstrap.sh" >&2
        exit 1
    fi
done
command -v git &> /dev/null || { echo "❌ Error: git is required to validate $AGE_RECIPIENTS" >&2; exit 1; }

# --- RECIPIENTS (PUBLIC KEY) VALIDATION ---
# Everything here runs BEFORE Docker is touched, so a bad key file never costs downtime.
# Sets RECIPIENT_COUNT (number of real recipients) on success.
validate_recipients() {
    local file="$1" real dir base ref rc
    local -a git_q

    if [ ! -f "$file" ] || [ ! -r "$file" ] || [ ! -s "$file" ]; then
        echo "❌ Recipients file missing, unreadable or empty: $file"
        return 1
    fi

    # Count real entries (skip comments and blank lines, CRLF-safe)
    RECIPIENT_COUNT=$(tr -d '\r' < "$file" | grep -cvE '^[[:space:]]*(#|$)' || true)
    if [ "$RECIPIENT_COUNT" -lt 1 ]; then
        echo "❌ No recipients found in $file (only comments or blank lines)."
        return 1
    fi

    # The file must be exactly what was reviewed in git. Root + user-owned repo needs
    # safe.directory, or git refuses with "dubious ownership".
    real=$(realpath "$file")
    dir=$(dirname "$real")
    base=$(basename "$real")
    git_q=(git -c safe.directory='*' -C "$dir")

    if ! "${git_q[@]}" ls-files --error-unmatch -- "$base" >/dev/null 2>&1; then
        echo "❌ $file is not tracked in git. Commit it (via PR) before running backups."
        return 1
    fi

    # Prefer origin/main (the PR-reviewed truth); fall back to HEAD if there is no remote ref.
    ref="HEAD"
    "${git_q[@]}" rev-parse --verify -q origin/main >/dev/null 2>&1 && ref="origin/main"

    rc=0
    "${git_q[@]}" diff --quiet "$ref" -- "$base" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 1 ]; then
        echo "❌ $file differs from $ref. Refusing to encrypt to an unreviewed key."
        echo "   Inspect with: git -C $dir diff $ref -- $base"
        return 1
    elif [ "$rc" -ne 0 ]; then
        echo "❌ Could not compare $file against $ref (git exit $rc)."
        return 1
    fi

    # Final word goes to age itself: it must parse every recipient.
    local err
    if ! err=$(age -e -R "$file" -o /dev/null </dev/null 2>&1); then
        echo "❌ age rejected $file:"
        sed 's/^/     /' <<< "$err" | head -3
        return 1
    fi

    return 0
}

validate_recipients "$AGE_RECIPIENTS" || exit 1
echo "🔑 Recipients OK: $RECIPIENT_COUNT post-quantum key(s), matches git."

# --- ONE-TIME VERIFICATION KEY ---
# Generated fresh every run and kept ONLY in this shell's memory (never exported,
# never written to disk, never on a command line). The archive is encrypted to the
# real recipients AND this key; decrypting with it proves the exact file on disk is
# intact. It is discarded right after verification.
if ! TMP_KEY=$(age-keygen 2>/dev/null) || [[ "$TMP_KEY" != *AGE-SECRET-KEY-PQ-1* ]]; then
    echo "❌ Failed to generate a post-quantum verification key."
    exit 1
fi
if ! TMP_RECIPIENT=$(age-keygen -y <(printf '%s\n' "$TMP_KEY") 2>/dev/null) || [[ "$TMP_RECIPIENT" != age1pq1* ]]; then
    echo "❌ Failed to derive the verification recipient."
    exit 1
fi

# Round-trip self-test with the exact recipient set, still before Docker goes down.
# Also rejects classic keys: age refuses to mix them with the post-quantum verification key.
PROBE_ERR=$(mktemp)
if ! PROBE=$(printf 'probe' \
        | age -e -R "$AGE_RECIPIENTS" -r "$TMP_RECIPIENT" 2>"$PROBE_ERR" \
        | age -d -i <(printf '%s\n' "$TMP_KEY") 2>>"$PROBE_ERR") || [ "$PROBE" != "probe" ]; then
    echo "❌ Encryption self-test failed. Not touching Docker."
    sed 's/^/     /' "$PROBE_ERR" | grep -v 'report unexpected' | head -3 || true
    rm -f "$PROBE_ERR"
    exit 1
fi
rm -f "$PROBE_ERR"
EXPECTED_STANZAS=$((RECIPIENT_COUNT + 1))

mkdir -p "$BACKUP_DIR"
mkdir -p "$(dirname "$RUNNING_STACKS_FILE")"

# So `local-opt-backup-recover.sh` can delete the stacks file as user
chown "$BACKUP_USER": "$(dirname "$RUNNING_STACKS_FILE")"

# --- FUNCTIONS ---
# HEARTBEAT FUNCTION
keep_kuma_alive() {
    while true; do
        curl -fsS --retry 3 "$KUMA_HC_URL" > /dev/null || true
        sleep 240
    done
}

# Restart stacks if the script died after the down loop
RESTORE_PENDING=0

start_stacks() {
    [ -f "$RUNNING_STACKS_FILE" ] || { echo "⚠️  No snapshot found. Skipping stack startup."; return 0; }
    while IFS= read -r stack_dir; do
        [ -f "$stack_dir/compose.yml" ] || continue
        name=$(basename "$stack_dir")
        if out=$(docker compose -f "$stack_dir/compose.yml" up -d 2>&1 </dev/null); then
            if grep -q 'Pulled' <<< "$out"; then
                echo "  ✅ $name started (new images pulled)"
            else
                echo "  ✅ $name started"
            fi
        else
            echo "  ⚠️ Failed to start $name"
            sed 's/^/      /' <<< "$out"
        fi
    done < "$RUNNING_STACKS_FILE"
}

HEARTBEAT_PID=""

# SAFETY & CLEANUP FUNCTION
cleanup() {
    set +e

    # 0. Drop the verification key from memory
    unset TMP_KEY TMP_RECIPIENT

    # 1. Kill Heartbeat
    if [ -n "$HEARTBEAT_PID" ]; then
        kill "$HEARTBEAT_PID" 2>/dev/null || true
        wait "$HEARTBEAT_PID" 2>/dev/null || true
    fi

    # 2. Ensure Docker is unmasked and started
    # Only restore Docker if it's not already running
    if ! docker info &>/dev/null; then
        echo "Restoring Docker Services..."
        systemctl unmask --runtime docker.socket 2>/dev/null
        systemctl start containerd docker.socket docker.service 2>/dev/null
        for _ in $(seq 1 30); do docker info &>/dev/null && break; sleep 2; done
    fi

    # 3. Restore stacks if the script died after a down loop
    if [ "$RESTORE_PENDING" = 1 ]; then
        RESTORE_PENDING=0
        echo "Restoring stacks after interrupted backup..."
        start_stacks
    fi

    # 4. Remove lock & temp files. Keep the stacks snapshot if Docker never came back,
    #    so the recovery script (`local-opt-backup-recover.sh`) still has something to work from.
    rm -f "$LOCKFILE" /tmp/backup-uid.txt "${LISTING:-}"

    if docker info &>/dev/null; then
        rm -f "$RUNNING_STACKS_FILE"
        systemctl stop docker-backup-rescue.timer 2>/dev/null || true
    else
        echo "❌ CRITICAL: Docker is still unavailable."
        echo "   Rescue timer remains armed."
    fi
}

# Trap signals: EXIT (Success/Fail), INT (Ctrl+C), TERM (Kill), HUP (Disconnect)
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# TELEGRAM NOTICE (best effort, never fails the run)
tg_warn() {
    curl -fsS --max-time 10 \
        -d chat_id="${TELEGRAM_CHAT_ID:-}" \
        --data-urlencode "text=$1" \
        "https://api.telegram.org/bot${TELEGRAM_DANTE_BOT_TOKEN:-}/sendMessage" >/dev/null || true
}

# $1 = SKIPPED or FAILED, $2 = reason
offsite_alert() {
    echo "  ⚠️ Offsite sync $1: $2. Local backup remains intact."
    tg_warn "⚠️ $(hostname): backup OK locally, but offsite $1 ($2)."
}

# OFFSITE PRUNE (by the date in the file name, never by mtime)
# Removes docker-stacks-YYYY-MM-DD.tar.zst.age archives older than OFFSITE_KEEP_DAYS
# (default 30), but always keeps the newest OFFSITE_MIN_COPIES (default 3).
# Only touches files matching that pattern. Never fails the backup.
# On B2 `deletefile` only hides the file; the bucket lifecycle rule removes it afterwards.
prune_offsite() {
    local target="$1"
    local keep_days="${OFFSITE_KEEP_DAYS:-30}"
    local min_copies="${OFFSITE_MIN_COPIES:-3}"
    local cutoff listing f d idx=0 removed=0 failed=0

    if ! [[ "$keep_days" =~ ^[0-9]+$ && "$min_copies" =~ ^[0-9]+$ ]]; then
        echo "  ⚠️ OFFSITE_KEEP_DAYS/OFFSITE_MIN_COPIES must be whole numbers. Skipping prune."
        return 0
    fi
    cutoff=$(date -d "-${keep_days} days" +%F)

    if ! listing=$(rclone lsf --files-only --include "docker-stacks-*.tar.zst.age" "${target}/" 2>&1); then
        echo "  ⚠️ Could not list offsite archives, skipping prune: ${listing}"
        tg_warn "⚠️ $(hostname): offsite prune skipped (could not list ${target})."
        return 0
    fi

    # Newest first; the first $min_copies are always kept.
    while IFS= read -r f; do
        [[ "$f" =~ ^docker-stacks-([0-9]{4}-[0-9]{2}-[0-9]{2})\.tar\.zst\.age$ ]] || continue
        d="${BASH_REMATCH[1]}"
        idx=$((idx + 1))
        if [ "$idx" -le "$min_copies" ]; then continue; fi
        if [[ "$d" < "$cutoff" ]]; then
            if rclone deletefile "${target}/${f}"; then
                removed=$((removed + 1))
                echo "  🧹 Pruned $f"
            else
                failed=$((failed + 1))
                echo "  ⚠️ Failed to prune $f"
            fi
        fi
    done < <(printf '%s\n' "$listing" | sort -r)

    echo "  🧹 Offsite prune: removed ${removed}, failed ${failed} (keeping newest ${min_copies} plus anything newer than ${cutoff})."
    if [ "$failed" -gt 0 ]; then
        tg_warn "⚠️ $(hostname): offsite prune failed for ${failed} archive(s)."
    fi
    return 0
}

echo "--- [1/2] Starting Docker Stacks Backup ---"

keep_kuma_alive >/dev/null 2>&1 &
HEARTBEAT_PID=$!

# --- PRE-BACKUP WARNING (scheduled runs only) ---
if [ -z "${BACKUP_MANUAL:-}" ] && [ ! -t 0 ]; then
    echo "Warning dispatched (best effort), waiting 5 min before taking Docker down..."
    tg_warn "⚠️ $(hostname): weekly backup starts in 5 min. Docker will be down for the duration and restart on its own."
    sleep 300
fi

# Wait for a running GitOps deploy (it holds sync.lock) before taking Docker down.
# Kept for the rest of the run, so git-auto-sync stays out of the stacks while they are archived.
SYNC_LOCK="${STACKS_DIR}/.git/sync.lock"
if [ -e "$SYNC_LOCK" ]; then
    exec 8>>"$SYNC_LOCK"
    if ! flock -w 1200 8; then
        tg_warn "⚠️ $(hostname): backup aborted, a GitOps deploy held the stacks lock for 20 min."
        exit 1
    fi
fi

# Snapshot running stacks before shutdown
: > "$RUNNING_STACKS_FILE"
for stack_dir in "$STACKS_DIR"/*/; do
    if [ -f "$stack_dir/compose.yml" ]; then
        if [ -n "$(docker compose -f "$stack_dir/compose.yml" ps -q --status running 2>/dev/null)" ]; then
            echo "$stack_dir" >> "$RUNNING_STACKS_FILE"
        fi
    fi
done
echo "Captured $(wc -l < "$RUNNING_STACKS_FILE") running stack(s)."

# Write backup UID/GID metadata
echo "$(id -u "$BACKUP_USER"):$(id -g "$BACKUP_USER")" > /tmp/backup-uid.txt

# Arm the rescue timer BEFORE anything is stopped
systemctl stop docker-backup-rescue.timer docker-backup-rescue.service 2>/dev/null || true
systemd-run --quiet --collect --unit=docker-backup-rescue --on-active=120m \
    /opt/rabbit-hole/local-opt-backup-recover.sh

RESTORE_PENDING=1
echo "Stopping stacks gracefully..."
if [ -f "$RUNNING_STACKS_FILE" ]; then
    while IFS= read -r stack_dir; do
        if [ -f "$stack_dir/compose.yml" ]; then
            name=$(basename "$stack_dir")
            t0=$SECONDS
            if out=$(docker compose -f "$stack_dir/compose.yml" down --timeout 120 2>&1 </dev/null); then
                echo "  ⏹️ $name stopped ($((SECONDS - t0))s)"
            else
                echo "  ⚠️ $name did not stop cleanly"
                sed 's/^/      /' <<< "$out"
            fi
        fi
    done < "$RUNNING_STACKS_FILE"
fi


echo "Stopping and masking Docker..."
systemctl mask --runtime docker.socket
systemctl stop docker.socket docker.service containerd

echo "Creating backup (ZSTD)..."

# Strip both the leading and trailing slashes for exact tar matching
STACKS_DIR="${STACKS_DIR#/}"; STACKS_DIR="${STACKS_DIR%/}"
CTRL_DIR="${CTRL_DIR#/}"; CTRL_DIR="${CTRL_DIR%/}"
HOME_DIR="${HOME_DIR#/}"; HOME_DIR="${HOME_DIR%/}"

# Use real paths only, never a path through a symlink
# It saves only the link, not the contents
BACKUP_PATHS=(
    "$STACKS_DIR"
    "$CTRL_DIR"
    "$HOME_DIR/scripts"
    "$HOME_DIR/.ssh"
    "$HOME_DIR/.local/share/mkcert"
    "etc/ssh"
    "var/lib/tailscale"
    "tmp/backup-uid.txt"
)

set +e

timeout 60m tar --use-compress-program="zstd -9 -T0 --long" -cf - \
    --exclude-from=<(build_excludes) \
    -C / \
    "${BACKUP_PATHS[@]}" \
| age -e -R "$AGE_RECIPIENTS" -r "$TMP_RECIPIENT" -o "$BACKUP_DIR/$DOCKER_FILENAME"

STATUSES=("${PIPESTATUS[@]}")
TAR_EXIT_CODE=${STATUSES[0]}
AGE_EXIT_CODE=${STATUSES[1]}

set -e

# Explicit restart for immediate healthchecks
systemctl unmask --runtime docker.socket
systemctl start containerd docker.socket docker.service

echo "Waiting for Docker socket..."
for _ in $(seq 1 30); do
    if docker info &>/dev/null; then break; fi
    sleep 2
done

if ! docker info &>/dev/null; then
    echo "❌ Docker failed to start after 60s!"
    exit 1
fi

echo "Starting previously-running stacks..."
start_stacks
RESTORE_PENDING=0
systemctl stop docker-backup-rescue.timer 2>/dev/null || true

# Validation
if [[ ( $TAR_EXIT_CODE -eq 0 || $TAR_EXIT_CODE -eq 1 ) && $AGE_EXIT_CODE -eq 0 ]]; then
    if [ $TAR_EXIT_CODE -eq 1 ]; then
        echo "⚠️  Backup succeeded with warnings (some files changed during read)."
    else
        echo "✅ Backup successful."
    fi

    echo "Verifying backup integrity..."
    ARCHIVE="$BACKUP_DIR/$DOCKER_FILENAME"

    # 1. Header check (no key needed): post-quantum, and exactly our recipients + the verification key.
    INSPECT=$(age-inspect --json "$ARCHIVE" 2>&1) || INSPECT=""
    STANZAS=$(grep -c '"mlkem768x25519"' <<< "$INSPECT" || true)
    if ! grep -q '"postquantum": "yes"' <<< "$INSPECT" || [ "$STANZAS" -ne "$EXPECTED_STANZAS" ]; then
        echo "❌ Header check FAILED (expected $EXPECTED_STANZAS post-quantum recipients, found $STANZAS)."
        rm -f "$ARCHIVE"
        exit 1
    fi
    echo "✅ Header OK: post-quantum, $STANZAS recipient(s) incl. verification key"

    # 2. Full decrypt of the exact file on disk with the one-time key. age authenticates
    #    every chunk, so any corruption fails here; tar --zstd checks compression + structure.
    LISTING=$(mktemp)
    set +e
    age -d -i <(printf '%s\n' "$TMP_KEY") "$ARCHIVE" | tar --zstd -tf - > "$LISTING"
    VERIFY_STATUSES=("${PIPESTATUS[@]}")
    set -e
    unset TMP_KEY TMP_RECIPIENT

    if [ "${VERIFY_STATUSES[0]}" -ne 0 ] || [ "${VERIFY_STATUSES[1]}" -ne 0 ] || [ ! -s "$LISTING" ]; then
        echo "❌ Verification FAILED (age=${VERIFY_STATUSES[0]} tar=${VERIFY_STATUSES[1]}). Archive is corrupt."
        rm -f "$ARCHIVE" "$LISTING"
        exit 1
    fi
    echo "✅ Archive decrypts and extracts cleanly — $(du -h "$ARCHIVE" | cut -f1)"

    # 3. Every configured path must be inside.
    for p in "${BACKUP_PATHS[@]}"; do
        if ! grep -qE "^${p}(/|$)" "$LISTING"; then
            echo "❌ Missing from archive: $p"
            rm -f "$LISTING" "$ARCHIVE"
            exit 1
        fi
    done
    rm -f "$LISTING"
    echo "✅ Archive contents verified"

    ls -1t "$BACKUP_DIR"/docker-stacks-*.tar.zst.age \
        | tail -n +3 \
        | xargs -r rm -f

    # --- OFFSITE REPLICATION ---
    echo "☁️ Checking offsite replication..."
    if [ -z "${OFFSITE_BACKUP_TARGET:-}" ]; then
        offsite_alert "SKIPPED" "OFFSITE_BACKUP_TARGET not set in .env"
    elif command -v rclone &>/dev/null; then
        REMOTE_NAME="${OFFSITE_BACKUP_TARGET%%:*}" # Extracts "b2", "gdrive", "r2", etc.

        # Verify the remote actually exists in rclone.conf before running
        remotes="$(rclone listremotes 2>/dev/null || true)"
        if grep -Fxq "${REMOTE_NAME}:" <<<"$remotes"; then
            echo "  → Uploading verified archive to ${REMOTE_NAME} (${OFFSITE_BACKUP_TARGET})..."
            if rclone copy "$ARCHIVE" "${OFFSITE_BACKUP_TARGET}/" \
                --stats 30s --stats-one-line --stats-log-level NOTICE; then
                echo "  ✅ Offsite upload successful."
                prune_offsite "${OFFSITE_BACKUP_TARGET}"
            else
                offsite_alert "FAILED" "upload to ${REMOTE_NAME} failed, check network or credentials"
            fi
        else
            offsite_alert "SKIPPED" "rclone remote '${REMOTE_NAME}:' not configured"
        fi
    else
        offsite_alert "SKIPPED" "rclone not installed"
    fi
elif [ $TAR_EXIT_CODE -eq 124 ]; then
    echo "❌ Backup TIMED OUT (>60m). Docker restarted."
    rm -f "$BACKUP_DIR/$DOCKER_FILENAME"
    exit 1
else
    echo "❌ Backup pipeline failed (tar=$TAR_EXIT_CODE age=$AGE_EXIT_CODE)"
    rm -f "$BACKUP_DIR/$DOCKER_FILENAME"
    exit 1
fi

# Healthcheck — only check stacks we actually restarted
echo "Waiting for containers to settle..."
INTERVAL=10
MAX_ATTEMPTS=30 # 30 attempts * 10 seconds = 300 seconds (5 minutes)
HEALTH_WARNINGS=""
RECENT_FAILURES="" # Memory of containers failing near the end

if [ ! -f "$RUNNING_STACKS_FILE" ]; then
    echo "⚠️  No snapshot found. Skipping health check."
else
    # Global timeout loop prevents the script from ever getting stuck forever
    for (( attempt=1; attempt<=MAX_ATTEMPTS; attempt++ )); do
        ALL_HEALTHY=true
        CURRENT_STUCK=""

        while IFS= read -r stack_dir; do
            if [ -f "$stack_dir/compose.yml" ]; then
                PROBLEMS=$(docker compose -f "$stack_dir/compose.yml" ps -a \
                    --format '{{.Name}} {{.Status}}' 2>/dev/null \
                    | awk '
                        tolower($0) ~ /unhealthy/  { print $1 " unhealthy"; next }
                        tolower($0) ~ /exited/     { print $1 " exited"; next }
                        tolower($0) ~ /restarting/ { print $1 " restarting"; next }
                    ' || true)

                if [ -n "$PROBLEMS" ]; then
                    ALL_HEALTHY=false
                    CURRENT_STUCK+="$PROBLEMS"$'\n'
                fi
            fi
        done < "$RUNNING_STACKS_FILE"

        # --- THE FLAPPER TRAP ---
        if [ "$attempt" -ge "$((MAX_ATTEMPTS - 3))" ] && [ "$ALL_HEALTHY" = false ]; then
            RECENT_FAILURES+="$CURRENT_STUCK"
        fi

        if [ "$ALL_HEALTHY" = true ]; then
            if [ -z "$RECENT_FAILURES" ]; then
                echo "✅ All containers healthy."
                break
            fi
        fi

        if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
            echo "⏳ Some containers not yet healthy, rechecking in ${INTERVAL}s (Attempt $attempt/$MAX_ATTEMPTS)..."
            echo "$CURRENT_STUCK" | sed '/^$/d' | awk '{print "  • " $1 " (" $2 ")"}'
            sleep $INTERVAL
        fi
    done

    # Final report: Use our memory of recent failures if we have them,
    # or CURRENT_STUCK if we just flat-out timed out.
    if [ "$ALL_HEALTHY" = false ] || [ -n "$RECENT_FAILURES" ]; then
        # Combine current and recent failures, sort them, and remove duplicates
        COMBINED_FAILS=$(echo -e "${CURRENT_STUCK}\n${RECENT_FAILURES}")
        HEALTH_WARNINGS=$(echo "$COMBINED_FAILS" | sed '/^$/d' | awk '{print "  • " $1 " (" $2 ")"}' | sort -u)

        echo "⚠️  Containers still unhealthy or flapping after timeout:"
        echo "$HEALTH_WARNINGS" && tg_warn "⚠️ $(hostname): backup finished, but some containers need attention:
${HEALTH_WARNINGS}"
    fi
fi

echo "🎉 Backup finished successfully."
[ -n "$HEALTH_WARNINGS" ] && echo "⚠️  Note: some containers may need attention (see above)."
exit 0