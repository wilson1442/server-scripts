#!/usr/bin/env bash
###############################################################################
# start.sh
# Interactive menu for picking and running the scripts in this repository.
#
# PREREQUISITES: root, or sudo. Run it in a terminal.
# USAGE:         ./start.sh
#
# Set NO_COLOR=1 to turn off color.
###############################################################################

# No `set -e`: a script that reports problems must not close the menu.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Add new scripts here as "name|group|description". Each one lives at
# <name>/<name>.sh. An optional .env and install.sh are picked up automatically.
# Scripts are listed in this order, under a heading for each group.
SCRIPTS=(
    "server-health-check|Checks|CPU, memory, disks, RAID, and ZFS. Sends a report"
    "server-security-check|Checks|SSH keys, password login, and fail2ban jails"
    "server-update-check|Checks|Pending updates, restarts, and end of support"
    "server-exposure-check|Checks|Open network ports and the program behind each"
    "server-firewall-check|Checks|Firewall status, default policy, and rules"
    "server-setup|Setup|New server: user, SSH key, fail2ban, firewall"
    "server-wazuh-agent|Setup|Install the Wazuh agent and connect it"
)

# Shown beside each group heading.
declare -A GROUP_NOTE=(
    [Checks]="Change nothing unless you answer yes at a prompt"
    [Setup]="Changes this server. Asks before each step"
)

if [[ ! -t 0 || ! -t 1 ]]; then
    printf 'Error: start.sh is interactive. Run it in a terminal.\n' >&2
    exit 1
fi

if (( EUID != 0 )); then
    if command -v sudo &>/dev/null; then
        printf 'These scripts need root. Restarting with sudo...\n'
        exec sudo bash "${REPO_DIR}/start.sh"
    fi
    printf 'Error: run as root.\n' >&2
    exit 1
fi

# Ctrl+C stops the running script and returns to the menu.
trap ':' INT

# --- Appearance --------------------------------------------------------------
BOLD="" DIM="" ACCENT="" GREEN="" YELLOW="" RED="" RESET=""
if [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' ACCENT=$'\033[1;36m'
    GREEN=$'\033[1;32m' YELLOW=$'\033[1;33m' RED=$'\033[1;31m' RESET=$'\033[0m'
fi

# Line-drawing characters where the terminal can show them, plain ones elsewhere.
H="-" V="|" TL="+" TR="+" BL="+" BR="+"
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) H="─" V="│" TL="┌" TR="┐" BL="└" BR="┘" ;;
esac

# COLS is the terminal width. WIDTH is the width of boxes and rules.
size_screen() {
    COLS="$(stty size 2>/dev/null | cut -d' ' -f2)"
    [[ "$COLS" =~ ^[0-9]+$ ]] && (( COLS >= 40 )) || COLS=80
    WIDTH=$(( (COLS > 80 ? 80 : COLS) - 4 ))
}

# Clears the visible screen and leaves the scrollback alone.
clear_screen() { [[ "${TERM:-dumb}" == "dumb" ]] || printf '\033[H\033[2J'; }

fit() {
    if (( ${#1} > $2 && $2 > 3 )); then printf '%s...' "${1:0:$(( $2 - 3 ))}"; else printf '%s' "$1"; fi
}

# rule [LABEL]: a line across the screen, with an optional label in it.
rule() {
    local label="${1:-}" line
    if [[ -n "$label" ]]; then
        label="$(fit "$label" $(( WIDTH - 6 )))"
        printf -v line '%*s' "$(( WIDTH - ${#label} - 4 ))" ''
        printf '  %s%s%s %s%s%s %s%s%s\n' "$DIM" "$H$H" "$RESET" "$BOLD" "$label" "$RESET" "$DIM" "${line// /$H}" "$RESET"
    else
        printf -v line '%*s' "$WIDTH" ''
        printf '  %s%s%s\n' "$DIM" "${line// /$H}" "$RESET"
    fi
}

# box_row LEFT RIGHT LEFT_STYLE RIGHT_STYLE: one line inside the title box.
box_row() {
    local left="$1" right="$2" room=$(( WIDTH - 6 ))
    right="$(fit "$right" $(( room / 2 )))"
    left="$(fit "$left" $(( room - ${#right} - 2 )))"
    printf '  %s%s%s  %s%s%s%*s%s%s%s  %s%s%s\n' "$DIM" "$V" "$RESET" \
        "$3" "$left" "$RESET" "$(( room - ${#left} - ${#right} ))" '' \
        "$4" "$right" "$RESET" "$DIM" "$V" "$RESET"
}

# title_box TITLE TOP_RIGHT SUBTITLE BOTTOM_RIGHT
title_box() {
    local line
    printf -v line '%*s' "$(( WIDTH - 2 ))" ''
    line="${line// /$H}"
    printf '\n  %s%s%s%s%s\n' "$DIM" "$TL" "$line" "$TR" "$RESET"
    box_row "$1" "$2" "$ACCENT" "$BOLD"
    box_row "$3" "$4" "$DIM" "$DIM"
    printf '  %s%s%s%s%s\n' "$DIM" "$BL" "$line" "$BR" "$RESET"
}

# menu_row KEY LABEL DESCRIPTION. The description moves to its own line when
# the terminal is too narrow for one row.
LABEL_WIDTH=0
menu_row() {
    if (( 8 + LABEL_WIDTH + ${#3} <= COLS )); then
        printf '  %s%2s%s  %s%-*s%s  %s\n' "$ACCENT" "$1" "$RESET" "$BOLD" "$LABEL_WIDTH" "$2" "$RESET" "$3"
    else
        printf '  %s%2s%s  %s%s%s\n      %s\n' "$ACCENT" "$1" "$RESET" "$BOLD" "$2" "$RESET" "$3"
    fi
}

# Reads an answer into REPLY. Ctrl+C or Ctrl+D at a prompt quits.
ask() {
    read -r -p "$1" REPLY || { printf '\n'; exit 0; }
}

pause() { ask "  ${DIM}Press Enter to return to the menu.${RESET} "; }

# --- Server details for the title box ----------------------------------------
HOST="$(hostname -s 2>/dev/null || uname -n)"
OS_NAME="$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
if command -v pveversion &>/dev/null; then
    pve="$(timeout 5 pveversion 2>/dev/null | cut -d/ -f2)"
    [[ -n "$pve" ]] && OS_NAME="Proxmox VE ${pve}"
fi
OS_NAME="${OS_NAME:-Linux}"

# "up 3 days, 2 hours", keeping the two largest units.
up_time() { uptime -p 2>/dev/null | cut -d, -f1,2; }

# --- Running scripts ---------------------------------------------------------
# How each script's last run in this session ended, shown under it in the menu.
declare -A LAST_TAG=() LAST_TEXT=()

# Sets TAG, TEXT, and the shorter NOTE for exit status $1. Reports exit 0 with
# no warnings, 1 with warnings, and 2 if they could not run.
describe_status() {
    case "$1" in
        0)   TAG="${GREEN}[ OK ]${RESET}";  TEXT="finished with no warnings"; NOTE="no warnings" ;;
        1)   TAG="${YELLOW}[WARN]${RESET}"; TEXT="finished with warnings or errors"; NOTE="warnings or errors" ;;
        2)   TAG="${RED}[FAIL]${RESET}";    TEXT="could not run"; NOTE="$TEXT" ;;
        130) TAG="${DIM}[STOP]${RESET}";    TEXT="stopped with Ctrl+C"; NOTE="$TEXT" ;;
        *)   TAG="${RED}[FAIL]${RESET}";    TEXT="ended with exit status $1"; NOTE="$TEXT" ;;
    esac
}

# Runs one file in its own folder and process, with .env loaded if present.
run_file() {
    local dir="$1" file="$2" name="${1##*/}" status label="${1##*/}"
    [[ "$file" == "install.sh" ]] && label+=" setup"
    size_screen
    clear_screen
    printf '\n'
    rule "$label"
    printf '\n'
    (
        cd "$dir" || exit 1
        if [[ "$file" != "install.sh" && -f .env ]]; then
            set -a
            # shellcheck disable=SC1091
            . ./.env
            set +a
        fi
        exec bash "./$file"
    )
    status=$?
    size_screen
    printf '\n'
    rule
    describe_status "$status"
    if [[ "$file" == "install.sh" ]]; then
        (( status == 0 )) && TEXT="finished"
    else
        LAST_TAG["$name"]="$TAG"
        LAST_TEXT["$name"]="Last run $(date +%H:%M): ${NOTE}"
    fi
    printf '  %s %s %s\n\n' "$TAG" "$label" "$TEXT"
    pause
}

# Prints a note under a menu entry when there is something to say about it.
script_note() {
    local name="$1" dir="${REPO_DIR}/$1"
    if [[ ! -f "${dir}/${name}.sh" ]]; then
        printf '      %s[FAIL]%s Not downloaded yet\n' "$RED" "$RESET"
    elif [[ -n "${LAST_TEXT["$name"]:-}" ]]; then
        printf '      %s %s%s%s\n' "${LAST_TAG["$name"]}" "$DIM" "${LAST_TEXT["$name"]}" "$RESET"
    elif [[ -f "${dir}/install.sh" && ! -f "${dir}/.env" ]]; then
        printf '      %s[INFO]%s %sNot set up yet. Pick it to set it up%s\n' "$YELLOW" "$RESET" "$DIM" "$RESET"
    fi
}

open_script() {
    local name="$1" description="$2" dir="${REPO_DIR}/$1" message="" state

    if [[ ! -f "${dir}/${name}.sh" ]]; then
        printf '\n  %s[FAIL]%s %s is not downloaded. Run:\n\n' "$RED" "$RESET" "$name"
        printf '    git -C %s submodule update --init\n\n' "$REPO_DIR"
        pause
        return
    fi

    # Nothing to set up, so run it straight away.
    if [[ ! -f "${dir}/install.sh" ]]; then
        run_file "$dir" "${name}.sh"
        return
    fi

    while true; do
        state="Settings saved"
        [[ -f "${dir}/.env" ]] || state="Not set up yet"
        size_screen
        clear_screen
        title_box "$name" "$HOST" "$description" "$state"
        printf '\n'
        LABEL_WIDTH=26
        if [[ -f "${dir}/.env" ]]; then
            menu_row 1 "Run now" "Uses your saved settings"
        else
            menu_row 1 "Run now" "Needs setup first"
        fi
        menu_row 2 "Set up or change settings" "Explains each step before it asks"
        printf '\n'
        menu_row b "Back" ""
        printf '\n'
        [[ -n "$message" ]] && printf '  %s%s%s\n' "$YELLOW" "$message" "$RESET"
        message=""
        ask "  ${BOLD}Select${RESET} [1, 2, b]: "
        case "${REPLY,,}" in
            1)
                if [[ -f "${dir}/.env" ]]; then
                    run_file "$dir" "${name}.sh"
                    return
                fi
                message="It has no settings yet. Choose 2 to set it up." ;;
            2) run_file "$dir" install.sh ;;
            b) return ;;
            *) message="Please enter 1, 2, or b." ;;
        esac
    done
}

# --- Main menu ---------------------------------------------------------------
draw_menu() {
    local i name group description previous=""
    size_screen
    clear_screen
    title_box "SERVER SCRIPTS" "$HOST" "$OS_NAME" "$(up_time)"

    LABEL_WIDTH=0
    for i in "${SCRIPTS[@]}"; do
        name="${i%%|*}"
        (( ${#name} > LABEL_WIDTH )) && LABEL_WIDTH=${#name}
    done

    for i in "${!SCRIPTS[@]}"; do
        IFS='|' read -r name group description <<< "${SCRIPTS[i]}"
        if [[ "$group" != "$previous" ]]; then
            printf '\n  %s%s%s  %s%s%s\n\n' "$ACCENT" "${group^^}" "$RESET" "$DIM" "${GROUP_NOTE["$group"]:-}" "$RESET"
            previous="$group"
        fi
        menu_row "$(( i + 1 ))" "$name" "$description"
        script_note "$name"
    done
    printf '\n'
    menu_row q "Quit" ""
    printf '\n'
}

MESSAGE=""
while true; do
    draw_menu
    [[ -n "$MESSAGE" ]] && printf '  %s%s%s\n' "$YELLOW" "$MESSAGE" "$RESET"
    MESSAGE=""
    ask "  ${BOLD}Select${RESET} [1-${#SCRIPTS[@]}, q]: "
    if [[ "${REPLY,,}" == "q" ]]; then
        exit 0
    elif [[ "$REPLY" =~ ^[1-9][0-9]?$ ]] && (( REPLY <= ${#SCRIPTS[@]} )); then
        IFS='|' read -r pick_name _ pick_description <<< "${SCRIPTS[REPLY - 1]}"
        open_script "$pick_name" "$pick_description"
    elif [[ -n "$REPLY" ]]; then
        MESSAGE="Please enter a number from 1 to ${#SCRIPTS[@]}, or q."
    fi
done
