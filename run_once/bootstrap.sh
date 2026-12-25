#!/bin/bash
# @DESCRIPTION: Phase 1 Bootstrap: Decrypts & restores a Day-0 archive, fixes permissions, removes cloud-init and re-links blueprint git repos.
# @FREQUENCY: Run Once (Disaster Recovery)
# @CAPABILITIES:
#   • Instant disaster recovery by decrypting a full system archive without manual intervention.
#   • Auto‑maps backup file ownership to the current user, eliminating permission conflicts after restoration.
#   • Validates SSH keys and permissions, preventing lockout and ensuring secure remote access.
#   • Prevents accidental root execution, protecting the system during critical bootstrap operations.
#   • Offers dual‑mode operation: full restore or fresh deployment, adapting to recovery scenarios.
#   • Verifies age binary checksum before installation, ensuring tool integrity
#   • Takes the backup private key by hidden paste and keeps it in memory only, never on disk

set -euo pipefail
umask 0022

# ==============================================================================
# ⚙️ CONFIGURATION
# ==============================================================================
GIT_HOST="github.com"
GIT_USER="gravi-ctrl"
REPO_SCRIPTS="homelab-blueprint"
REPO_CTRL="ctrl-s-master"
REPO_STACKS="server-docker-backup"
B2_TARGET="b2:gravi-ctrl-homelab-backup"

DIR_SCRIPTS="$HOME/scripts"
DIR_CTRL="$HOME/ctrl_s_master"
DIR_STACKS="/opt/stacks"

# run sha256sum bootstrap.sh after every version bump
AGE_VERSION="v1.4.0"
AGE_SHA256="63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd"

# ==============================================================================

[[ $EUID -eq 0 ]] && { echo "ERROR: Don't run as root." >&2; exit 1; }

echo "======================================================="
echo " 🛡️  SERVER BOOTSTRAP: DEPLOYMENT MODE"
echo "======================================================="
echo "  1) Full Recovery (Restore from age-encrypted backup)"
echo "  2) Fresh Start   (Clone repos, no backup restoration)"
echo "======================================================="
while true; do
    read -r -p "Select an option [1-2]: " choice < /dev/tty
    case $choice in
        1) MODE="RESTORE"; break ;;
        2) MODE="FRESH"; break ;;
        *) echo "⚠️ Invalid option." ;;
    esac
done
echo ""

# ── Init Logging System ───────────────────────────────────────
LOGFILE="/tmp/bootstrap-$(date +%Y%m%d_%H%M%S).log"
CURRENT="preflight"; IN_TASK=false
PASS_COUNT=0; SKIP_COUNT=0
START_TIME=$SECONDS

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
DIM='\033[2m'
BOLD='\033[1m'
CYAN='\033[0;36m'
NC='\033[0m'

trap '
    $IN_TASK && printf "${RED}✗${NC}\n"
    printf "\n${RED}  ❌ FAILED → %s (line %d)${NC}\n" "$CURRENT" "$LINENO"
    printf "${RED}     See: %s${NC}\n" "$LOGFILE"
    exit 1
' ERR

header()  { printf "\n${CYAN}${BOLD} [%s] %s${NC}\n" "$1" "$2"; }
task()    { CURRENT="$1"; IN_TASK=true; printf "   %-52s " "$1"; echo -e "\n==> $1" >> "$LOGFILE"; }
pass()    { IN_TASK=false; PASS_COUNT=$((PASS_COUNT+1)); printf "${GREEN}✓${NC}"; [ -n "${1:-}" ] && printf " ${DIM}(%s)${NC}" "$1"; printf "\n"; }
skip()    { IN_TASK=false; SKIP_COUNT=$((SKIP_COUNT+1)); printf "${YELLOW}—${NC}"; [ -n "${1:-}" ] && printf " ${DIM}(%s)${NC}" "$1"; printf "\n"; }
quietly() { "$@" >> "$LOGFILE" 2>&1; }

printf "${BOLD} 🛡️  EXECUTING BOOTSTRAP${NC}\n"
printf "    ${DIM}Log → %s${NC}\n" "$LOGFILE"

# Cache sudo to prevent password prompts breaking the quiet logging
if ! sudo -v; then
    echo -e "${RED}❌ Sudo authentication failed.${NC}"; exit 1
fi
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done >/dev/null 2>&1 &

# ══════════════════════════════════════════════════════════════
# PHASE 0: CORE TOOLS (both modes)
# ══════════════════════════════════════════════════════════════
header "PHASE 0" "Core Tools"

task "Install base tools (zstd, curl)"
quietly sudo apt-get update
quietly sudo apt-get install -y zstd curl
pass

task "Install age ${AGE_VERSION} (pinned upstream)"
[[ "$(dpkg --print-architecture)" == "amd64" ]] || {
    echo -e "\n${RED}❌ ERROR: AGE_SHA256 is pinned for linux-amd64 only${NC}"; exit 1; }
if grep -qF "${AGE_VERSION#v}" < <(/usr/local/bin/age --version 2>/dev/null); then
    skip "already installed"
else
    AGE_TMP=$(mktemp -d)
    AGE_TGZ="$AGE_TMP/age-${AGE_VERSION}-linux-amd64.tar.gz"
    quietly curl -fsSL --proto '=https' --tlsv1.2 -o "$AGE_TGZ" \
        "https://github.com/FiloSottile/age/releases/download/${AGE_VERSION}/age-${AGE_VERSION}-linux-amd64.tar.gz"
    if ! echo "${AGE_SHA256}  ${AGE_TGZ}" | sha256sum -c --quiet - >>"$LOGFILE" 2>&1; then
        rm -rf "$AGE_TMP"
        echo -e "\n${RED}❌ ERROR: age checksum mismatch, refusing to install${NC}"; exit 1
    fi
    quietly tar -xzf "$AGE_TGZ" -C "$AGE_TMP"
    quietly sudo install -m 0755 "$AGE_TMP"/age/age* /usr/local/bin/
    rm -rf "$AGE_TMP"
    pass "$(/usr/local/bin/age --version)"
fi

# ══════════════════════════════════════════════════════════════
# PHASE 1: RESTORE OR FRESH
# ══════════════════════════════════════════════════════════════
# PHASE 1A: RESTORE
# ═══════════════
if [[ "$MODE" == "RESTORE" ]]; then
    header "PHASE 1A" "Restore Mode"

    # The private key is pasted, held in memory only, and never written to disk
    echo -e "${YELLOW}Paste the backup private key (AGE-SECRET-KEY-PQ-1…) from your password manager:${NC}"
    read -r -s -p "Key: " AGE_KEY < /dev/tty; echo
    AGE_KEY="${AGE_KEY//[[:space:]]/}"   # strip stray spaces/CR from the paste

    task "Validate decryption key"
    [[ "$AGE_KEY" == AGE-SECRET-KEY-PQ-1* ]] || {
        echo -e "\n${RED}❌ ERROR: That isn't a post-quantum age key (expected AGE-SECRET-KEY-PQ-1…).${NC}"; exit 1; }
    /usr/local/bin/age-keygen -y <(printf '%s\n' "$AGE_KEY") >/dev/null 2>&1 || {
        echo -e "\n${RED}❌ ERROR: Key is malformed (check the paste).${NC}"; exit 1; }
    pass

    BACKUP=$(ls -t "$HOME"/docker-stacks-*.tar.zst.age 2>/dev/null | head -1 || true)

    if [[ -z "$BACKUP" ]]; then
        echo -e "${YELLOW}No archive in $HOME. Fetch the latest from B2 (${B2_TARGET})?${NC}"
        read -r -p "[y/N]: " use_b2 < /dev/tty
        [[ "$use_b2" =~ ^[Yy]$ ]] || { echo -e "${RED}❌ ERROR: No backup archive found in $HOME${NC}"; exit 1; }

        read -r -p "B2 read-only key ID: " B2_ID < /dev/tty
        read -r -s -p "B2 read-only application key: " B2_KEY < /dev/tty; echo

        task "Install rclone"
        quietly sudo apt-get install -y rclone
        pass

        task "Download latest archive from B2"
        export RCLONE_CONFIG_B2_TYPE=b2 RCLONE_CONFIG_B2_ACCOUNT="$B2_ID" RCLONE_CONFIG_B2_KEY="$B2_KEY"
        # First, check whether B2 listing actually succeeds.
        # This distinguishes invalid credentials / access errors from an empty bucket.
        if ! B2_FILES=$(rclone lsf --files-only "${B2_TARGET%/}/" 2>>"$LOGFILE"); then
            echo -e "\n${RED}❌ ERROR: Failed to access B2.${NC}" >&2
            echo -e "   Check your B2 key ID, application key, bucket permissions, and network." >&2
            echo -e "   Rclone error details:" >&2
            tail -n 10 "$LOGFILE" >&2
            exit 1
        fi

        # Listing succeeded. Now look for the latest matching backup.
        LATEST=$(printf '%s\n' "$B2_FILES" |
            grep -E '^docker-stacks-.*\.tar\.zst\.age$' |
            sort | tail -1 || true)

        [[ -n "$LATEST" ]] || { echo -e "\n${RED}❌ ERROR: No archive found at ${B2_TARGET}${NC}"; exit 1; }
        quietly rclone copy "${B2_TARGET%/}/$LATEST" "$HOME/"
        unset B2_ID B2_KEY RCLONE_CONFIG_B2_TYPE RCLONE_CONFIG_B2_ACCOUNT RCLONE_CONFIG_B2_KEY
        BACKUP="$HOME/$LATEST"
        pass "$LATEST"
    else
        task "Locate backup archive"
        pass "$(basename "$BACKUP")"
    fi

    # age runs as this user (sudo would close the in-memory key pipe), so the archive must be readable
    [ -r "$BACKUP" ] || {
        echo -e "${RED}❌ ERROR: $BACKUP is not readable by $(whoami). Fix with: sudo chown $(whoami): \"$BACKUP\"${NC}"; exit 1; }

    task "Decrypt and extract system archive"
    # age runs as the user: sudo closes extra file descriptors, which would drop the <(…) key pipe.
    # Only tar needs root, to restore ownership.
    # shellcheck disable=SC2024  # log file is user-owned
    /usr/local/bin/age -d -i <(printf '%s\n' "$AGE_KEY") "$BACKUP" 2>>"$LOGFILE" | \
    sudo tar --zstd --same-owner --numeric-owner --transform="s,^home/[^/]\+,${HOME#/}," -xf - -C / >>"$LOGFILE" 2>&1
    unset AGE_KEY
    pass

    task "Fix extracted file ownership"
    if [ -f "/tmp/backup-uid.txt" ]; then
        IFS=: read -r B_UID B_GID < /tmp/backup-uid.txt
        if [[ -n "${B_UID:-}" && -n "${B_GID:-}" ]]; then
            quietly sudo find "$DIR_STACKS" "$DIR_SCRIPTS" "$DIR_CTRL" "$HOME/.ssh" \
                \( -uid "$B_UID" -o -gid "$B_GID" \) ! \( -uid "$(id -u)" -a -gid "$(id -g)" \) \
                -exec chown "$(id -u):$(id -g)" {} + || true
        fi
        quietly sudo rm -f /tmp/backup-uid.txt
        pass "UID/GID updated"
    else
        skip "no mapping file"
    fi

# ══════════════════════════════
# PHASE 1B: FRESH (PREFLIGHT)
# ══════════════════════════════
elif [[ "$MODE" == "FRESH" ]]; then
    header "PHASE 1B" "Fresh Start (Preflight)"

    echo -e "${YELLOW}${BOLD}📋 FRESH START SSH CHECKLIST (Required in ~/.ssh):${NC}"
    echo -e "   1. ${BOLD}authorized_keys${NC} : Your laptop/workstation public key (prevents lockout)"
    echo -e "   2. ${BOLD}Git Private Key${NC} : Key for ${GIT_HOST}"
    echo -e "   3. ${BOLD}config${NC}          : Host mappings (if using custom key names)\n"

    read -r -p "Have you placed your keys in ~/.ssh? [y/N]: " ready < /dev/tty
    [[ ! "$ready" =~ ^[Yy]$ ]] && { echo -e "\n${RED}🛑 Aborting.${NC} Populate ~/.ssh first."; exit 1; }

    task "Validate ~/.ssh files"
    [ -s "$HOME/.ssh/authorized_keys" ] || { echo -e "\n${RED}❌ ERROR: ~/.ssh/authorized_keys missing or empty!${NC}" >&2; exit 1; }

    [ -n "$(find "$HOME/.ssh" -maxdepth 1 -type f ! -name "*.pub" ! -name "known_hosts*" ! -name "authorized_keys" ! -name "config" -print -quit 2>/dev/null)" ] || {
        echo -e "\n${RED}❌ ERROR: No private keys found in ~/.ssh.${NC}" >&2; exit 1;
    }
    pass "files verified"
fi

# ══════════════════════════════════════════════════════════════
# PHASE 2: SYSTEM PREP
# ══════════════════════════════════════════════════════════════
header "PHASE 2" "System Prep"

task "Fix SSH permissions"
quietly sudo chown -R "$(id -u):$(id -g)" "$HOME/.ssh"
quietly chmod 700 "$HOME/.ssh"
quietly find "$HOME/.ssh" -type f -exec chmod 600 {} +
quietly find "$HOME/.ssh" -type f -name "*.pub" -exec chmod 644 {} +
[ -f "$HOME/.ssh/known_hosts" ] && quietly chmod 644 "$HOME/.ssh/known_hosts"
pass

task "Pre-seed known_hosts (${GIT_HOST})"
quietly touch "$HOME/.ssh/known_hosts"
ssh-keyscan -H "$GIT_HOST" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
pass

task "Test Git authentication"
GIT_TEST=$(ssh -T -o BatchMode=yes -o ConnectTimeout=5 "git@${GIT_HOST}" 2>&1 || true)
if grep -qiE "(successfully authenticated|hi there|welcome)" <<<"$GIT_TEST"; then
    pass "$GIT_HOST"
else
    echo -e "\n${RED}❌ ERROR: SSH authentication failed for ${GIT_HOST}.${NC}" >&2
    echo -e "   Check your private key or ~/.ssh/config mapping." >&2
    exit 1
fi

task "Remove cloud-init"
quietly sudo apt-get purge -y cloud-init
quietly sudo rm -rf /etc/cloud /etc/ssh/sshd_config.d/50-cloud-init.conf
quietly sudo systemctl restart ssh || true
pass

# ══════════════════════════════════════════════════════════════
# PHASE 3: REPOSITORIES
# ══════════════════════════════════════════════════════════════
header "PHASE 3" "Repositories"

setup_repo() {
    sudo mkdir -p "$1"
    [[ -z "$(ls -A "$1")" ]] && sudo chown -R "$(id -u):$(id -g)" "$1"

    if [ -d "$1/.git" ]; then
        git -C "$1" remote set-url origin "$2" || git -C "$1" remote add origin "$2"
        git -C "$1" fetch origin || return 1
        git -C "$1" rebase origin/main --autostash || true
    else
        git -C "$1" init -b main
        git -C "$1" remote add origin "$2"
        git -C "$1" fetch origin || { rm -rf "$1/.git"; return 1; }
        git -C "$1" checkout -f -B main origin/main
    fi

    if [ -f "$HOME/scripts/git-perms.sh" ]; then
        quietly bash "$HOME/scripts/git-perms.sh" apply "$1"
    fi
}

LINK_SUCCESS=true

task "Sync $REPO_SCRIPTS"
if quietly setup_repo "$DIR_SCRIPTS" "git@${GIT_HOST}:${GIT_USER}/${REPO_SCRIPTS}.git"; then
    pass
else
    LINK_SUCCESS=false; skip "failed"
fi

task "Sync $REPO_CTRL"
if quietly setup_repo "$DIR_CTRL" "git@${GIT_HOST}:${GIT_USER}/${REPO_CTRL}.git"; then
    pass
else
    LINK_SUCCESS=false; skip "failed"
fi

task "Sync $REPO_STACKS"
if quietly setup_repo "$DIR_STACKS" "git@${GIT_HOST}:${GIT_USER}/${REPO_STACKS}.git"; then
    pass
else
    LINK_SUCCESS=false; skip "failed"
fi

task "Restore system snapshots"
if quietly git -C "$DIR_SCRIPTS" fetch -q origin snapshots && \
   quietly git -C "$DIR_SCRIPTS" restore --source=origin/snapshots --worktree -- \
       run_once/system_configs run_once/dotfiles; then
    pass
else
    skip "no snapshots branch yet"
fi

# Optional: offsite upload key for the weekly backup
if grep -Fxq "${B2_TARGET%%:*}:" < <(rclone listremotes 2>/dev/null); then
    task "Configure B2 upload remote"; skip "already configured"
else
    echo -e "\n${YELLOW}B2 server (read-write) key. Press Enter or q to skip.${NC}"
    read -r -p "Key ID: " B2_ID < /dev/tty
    if [[ -z "$B2_ID" || "$B2_ID" == [qQ] ]]; then
        task "Configure B2 upload remote"; skip "set up later"
    else
        read -r -s -p "Application key: " B2_KEY < /dev/tty; echo
        task "Configure B2 upload remote"
        if { command -v rclone >/dev/null || quietly sudo apt-get install -y rclone; } &&
           rclone config create "${B2_TARGET%%:*}" b2 account "$B2_ID" key "$B2_KEY" >/dev/null 2>>"$LOGFILE" &&
           quietly rclone lsf "${B2_TARGET%/}/"; then
            pass "bucket reachable"
        else
            quietly rclone config delete "${B2_TARGET%%:*}" || true
            skip "failed, see log"
        fi
    fi
    unset B2_ID B2_KEY
fi

# ══════════════════════════════════════════════════════════════
# PHASE 4: CLEANUP
# ══════════════════════════════════════════════════════════════
header "PHASE 4" "Cleanup & Summary"

if [[ "$MODE" == "RESTORE" && -n "${BACKUP:-}" ]]; then
    task "Clean up backup archive"
    quietly rm -- "$BACKUP"
    pass
fi

task "Remove bootstrap script from $HOME"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
if [[ "$SCRIPT_DIR" == "$HOME" ]]; then
    quietly rm -f "${BASH_SOURCE[0]}"
    pass
else
    skip "script not in home dir"
fi

# ══════════════════════════════════════════════════════════════
# DONE
# ══════════════════════════════════════════════════════════════
ELAPSED=$(( SECONDS - START_TIME ))
WARNING_MSG=""
[[ "$LINK_SUCCESS" == false ]] && WARNING_MSG="${RED}\n                         (⚠️ Linking failed! Re-run this script, select \"Fresh Start\", and try again)${NC}"

printf "\n${GREEN}${BOLD} ✅ BOOTSTRAP PHASE COMPLETE${NC} ${DIM}(%dm %ds)${NC}\n" "$((ELAPSED/60))" "$((ELAPSED%60))"
printf "    ${GREEN}%d passed${NC} · ${YELLOW}%d skipped${NC}\n\n" "$PASS_COUNT" "$SKIP_COUNT"
printf "    ${DIM}Full log → %s${NC}\n\n" "$LOGFILE"
printf " ${BOLD}Next steps:${NC}\n"
printf "    1. ${BOLD}Run the installer:${NC} ${DIR_SCRIPTS}/run_once/setup.sh%b\n" "$WARNING_MSG"
printf "    2. ${BOLD}Re-open your SSH session.${NC}\n"
