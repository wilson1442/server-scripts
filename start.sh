#!/usr/bin/env bash
###############################################################################
# start.sh
# Interactive menu for picking and running the scripts in this repository.
#
# PREREQUISITES: root, or sudo. Run it in a terminal.
# USAGE:         ./start.sh
###############################################################################

# No `set -e`: a script that reports problems must not close the menu.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Add new scripts here as "name|description". Each one lives at
# <name>/<name>.sh. An optional .env and install.sh are picked up automatically.
SCRIPTS=(
    "server-health-check|Check CPU, memory, disks, RAID, ZFS, and network, then send a report"
    "server-security-check|List SSH keys, check password login, and show fail2ban jails"
    "server-update-check|List pending updates, check for a needed restart, and offer to install"
    "server-exposure-check|List open network ports and the program behind each"
    "server-firewall-check|Show firewall status and nftables rules"
    "server-setup|Set up a new server: updates, admin user, SSH key, fail2ban, firewall"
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

# Reads an answer into REPLY. Ctrl+C or Ctrl+D at a prompt quits.
ask() {
    read -r -p "$1" REPLY || { printf '\n'; exit 0; }
}

# Runs one file in its own folder and process, with .env loaded if present.
run_file() {
    local dir="$1" file="$2" status
    printf '\n--- %s ---\n\n' "$file"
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
    if (( status == 0 )); then
        printf '\n%s finished.\n' "$file"
    else
        printf '\n%s finished with warnings or errors (exit status %d).\n' "$file" "$status"
    fi
    ask 'Press Enter to return to the menu. '
}

open_script() {
    local name="$1" dir="${REPO_DIR}/$1"

    if [[ ! -f "${dir}/${name}.sh" ]]; then
        printf '\n%s is not downloaded. Run:\n  git -C %s submodule update --init\n' "$name" "$REPO_DIR"
        ask 'Press Enter to return to the menu. '
        return
    fi

    # Nothing to set up, so run it straight away.
    if [[ ! -f "${dir}/install.sh" ]]; then
        run_file "$dir" "${name}.sh"
        return
    fi

    while true; do
        printf '\n%s\n' "$name"
        if [[ -f "${dir}/.env" ]]; then
            printf '  1) Run now\n'
        else
            printf '  1) Run now (set it up first)\n'
        fi
        printf '  2) Set up or change settings\n'
        printf '  b) Back\n'
        ask 'Choice: '
        case "${REPLY,,}" in
            1)
                if [[ -f "${dir}/.env" ]]; then
                    run_file "$dir" "${name}.sh"
                    return
                fi
                printf '\nIt has no settings yet. Choose 2 to set it up.\n' ;;
            2) run_file "$dir" install.sh ;;
            b) return ;;
            *) printf 'Please enter 1, 2, or b.\n' ;;
        esac
    done
}

while true; do
    printf '\n=== SERVER SCRIPTS: %s ===\n\n' "$(hostname -s 2>/dev/null || uname -n)"
    for i in "${!SCRIPTS[@]}"; do
        printf '  %d) %s\n     %s\n' "$(( i + 1 ))" "${SCRIPTS[i]%%|*}" "${SCRIPTS[i]#*|}"
    done
    printf '  q) Quit\n\n'
    ask 'Pick a script: '
    if [[ "${REPLY,,}" == "q" ]]; then
        exit 0
    elif [[ "$REPLY" =~ ^[1-9][0-9]?$ ]] && (( REPLY <= ${#SCRIPTS[@]} )); then
        open_script "${SCRIPTS[REPLY - 1]%%|*}"
    else
        printf 'Please enter a number from 1 to %d, or q.\n' "${#SCRIPTS[@]}"
    fi
done
