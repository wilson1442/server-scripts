#!/usr/bin/env bash
###############################################################################
# server-setup.sh
# Sets up a new server, one step at a time, asking before each change:
#   time zone, updates, admin user, SSH key, automatic security updates,
#   fail2ban, and a firewall (ufw)
#
# PREREQUISITES: Ubuntu, Debian, or Proxmox (apt). Run as root in a terminal.
# USAGE:         server-setup.sh
# EXIT STATUS:   0 = finished, 1 = a step failed, 2 = could not run
#
# Safe to run again: steps that are already done are left alone.
# It does not turn off SSH passwords. server-security-check.sh does that, after
# checking that a key works.
###############################################################################

# No `set -e`: a failed step is reported and the next one is still offered.
set -uo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

if (( EUID != 0 )); then
    printf 'Error: run as root.\n' >&2
    exit 2
fi
if [[ ! -t 0 || ! -t 1 ]]; then
    printf 'Error: this script asks questions. Run it in a terminal.\n' >&2
    exit 2
fi
if ! command -v apt-get &>/dev/null; then
    printf 'Error: apt-get not found. This script supports Ubuntu, Debian, and Proxmox.\n' >&2
    exit 2
fi

IS_PROXMOX=0
command -v pveversion &>/dev/null && IS_PROXMOX=1

RED="" GREEN="" RESET=""
if [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    RED=$'\033[1;31m' GREEN=$'\033[1;32m' RESET=$'\033[0m'
fi

declare -a RESULTS=()
FAILED=0

step() { printf '\n=== %s ===\n' "$1"; }
done_()  { printf '%s[DONE] %s%s\n' "$GREEN" "$1" "$RESET"; RESULTS+=("[DONE] $1"); }
skip()   { printf '[SKIP] %s\n' "$1"; RESULTS+=("[SKIP] $1"); }
failed() { printf '%s[FAIL] %s%s\n' "$RED" "$1" "$RESET" >&2; RESULTS+=("[FAIL] $1"); FAILED=1; }

# Ctrl+D at any question stops the script.
ask() { read -r -p "$1" REPLY || { printf '\nStopped.\n'; exit 1; }; }
ask_yes() {
    ask "$1 (y/N) "
    [[ "${REPLY,,}" =~ ^(y|yes)$ ]]
}

LISTS_FRESH=0
refresh_lists() {
    (( LISTS_FRESH )) && return 0
    apt-get -q -o DPkg::Lock::Timeout=60 update && LISTS_FRESH=1
}
is_installed() { [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" == "installed" ]]; }
install_packages() {
    local package
    local -a missing=()
    for package in "$@"; do is_installed "$package" || missing+=("$package"); done
    (( ${#missing[@]} )) || return 0
    refresh_lists || printf 'Package lists could not be refreshed. Trying anyway.\n' >&2
    apt-get -y -o DPkg::Lock::Timeout=60 install "${missing[@]}"
}

# --- Time zone ---------------------------------------------------------------
setup_timezone() {
    local current
    step "TIME ZONE"
    current="$(timedatectl show -p Timezone --value 2>/dev/null)"
    [[ -n "$current" ]] || current="$(cat /etc/timezone 2>/dev/null || echo unknown)"
    printf 'Current time zone: %s\n' "$current"
    while true; do
        ask 'New time zone, such as America/New_York (Enter to keep): '
        if [[ -z "$REPLY" || "$REPLY" == "$current" ]]; then
            skip "Time zone kept as ${current}"
            return
        fi
        [[ "$REPLY" =~ ^[A-Za-z0-9_+/-]+$ && -f "/usr/share/zoneinfo/${REPLY}" ]] && break
        printf 'Unknown time zone. To see them all, run: timedatectl list-timezones\n'
    done
    if timedatectl set-timezone "$REPLY"; then
        done_ "Time zone set to ${REPLY}"
    else
        failed "Could not set the time zone"
    fi
}

# --- Updates -----------------------------------------------------------------
setup_updates() {
    step "UPDATES"
    if ! ask_yes 'Install all available updates?'; then
        skip "Updates"
        return
    fi
    refresh_lists
    # No -y: apt shows what will change and asks once more if needed.
    if apt-get -o DPkg::Lock::Timeout=60 dist-upgrade && (( LISTS_FRESH )); then
        done_ "Updates installed"
    else
        failed "Updates were not completed"
    fi
}

# --- Admin user --------------------------------------------------------------
KEY_USER="root"

setup_user() {
    local user
    step "ADMIN USER"
    printf 'An admin user can log in and run commands with sudo, so you do not need to log in as root.\n'
    while true; do
        ask 'User name to create or make an admin (Enter to skip): '
        user="$REPLY"
        if [[ -z "$user" ]]; then
            skip "Admin user"
            return
        fi
        [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && break
        printf 'Use lowercase letters, numbers, - and _, starting with a letter.\n'
    done
    if [[ "$user" == "root" ]]; then
        skip "Admin user (root already has full access)"
        return
    fi

    if ! install_packages sudo; then
        failed "Could not install sudo, so no admin user was set up"
        return
    fi
    if id "$user" &>/dev/null; then
        # Giving admin rights to a system account would be a security hole.
        if (( $(id -u "$user") < 1000 )); then
            failed "${user} is a system account, so it was not made an admin"
            return
        fi
        ask_yes "${user} already exists. Make sure it is an admin?" || { skip "Admin user"; return; }
    else
        if ! useradd -m -s /bin/bash "$user"; then
            failed "Could not create ${user}"
            return
        fi
        printf 'Choose a password for %s. sudo will ask for it.\n' "$user"
        until passwd "$user"; do
            ask_yes 'That did not work. Try again?' && continue
            printf 'Set it later with: passwd %s. Until then, sudo will not work for them.\n' "$user"
            break
        done
    fi
    if usermod -aG sudo "$user"; then
        KEY_USER="$user"
        done_ "${user} is an admin"
    else
        failed "Could not make ${user} an admin"
    fi
}

# --- SSH key -----------------------------------------------------------------
setup_key() {
    local user home key type
    step "SSH KEY"
    ask "Add an SSH key for which user? (Enter for ${KEY_USER}, - to skip): "
    user="${REPLY:-$KEY_USER}"
    if [[ "$user" == "-" ]]; then
        skip "SSH key"
        return
    fi
    if ! id "$user" &>/dev/null; then
        failed "There is no user called ${user}, so no key was added"
        return
    fi
    home="$(getent passwd "$user" | cut -d: -f6)"

    printf 'On your own computer, show your public key with one of these:\n'
    printf '  cat ~/.ssh/id_ed25519.pub\n  cat ~/.ssh/id_rsa.pub\n'
    printf 'No key yet? Create one there with: ssh-keygen -t ed25519\n\n'
    while true; do
        ask 'Paste the public key (Enter to skip): '
        key="${REPLY%$'\r'}"
        if [[ -z "$key" ]]; then
            skip "SSH key"
            return
        fi
        if [[ "$key" == *"PRIVATE KEY"* ]]; then
            printf '%sThat is a PRIVATE key. Never share it. Paste the one ending in .pub%s\n' "$RED" "$RESET"
            # Drop the rest of the paste so it is not read as more answers.
            while read -r -t 0.3 _; do :; done
            continue
        fi
        # Must start with the key type, so options like command= are refused.
        if [[ "$key" =~ ^(ssh|ecdsa|sk-ssh|sk-ecdsa)-[^[:space:]]+[[:space:]]+AAAA ]] \
            && type="$(ssh-keygen -lf /dev/stdin <<< "$key" 2>/dev/null)"; then
            break
        fi
        printf 'That is not a valid public key. It should start with ssh-ed25519 or ssh-rsa.\n'
    done

    # Written as that user, so links in their home cannot redirect root's writes.
    # shellcheck disable=SC2016  # expanded by the inner shell
    if runuser -u "$user" -- sh -c '
        umask 077
        cd "$1" && mkdir -p .ssh && chmod 700 .ssh || exit 1
        file=.ssh/authorized_keys
        touch "$file" || exit 1
        grep -qxF -- "$2" "$file" && exit 0
        [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ] && echo >> "$file"
        printf "%s\n" "$2" >> "$file"
        chmod 600 "$file" 2>/dev/null
        grep -qxF -- "$2" "$file"' sh "$home" "$key"; then
        done_ "SSH key added for ${user}: ${type}"
        printf 'Test it now in a second window before you go on.\n'
    else
        failed "Could not add the SSH key for ${user}"
    fi
}

# --- Automatic security updates ----------------------------------------------
setup_auto_updates() {
    step "AUTOMATIC SECURITY UPDATES"
    if (( IS_PROXMOX )); then
        skip "Automatic updates (update Proxmox hosts by hand)"
        return
    fi
    if is_installed unattended-upgrades \
        && [[ "$(apt-config dump 2>/dev/null | sed -n 's/^APT::Periodic::Unattended-Upgrade "\(.*\)";$/\1/p' | tail -n 1)" =~ ^[1-9] ]] \
        && systemctl -q is-enabled apt-daily-upgrade.timer 2>/dev/null; then
        skip "Automatic security updates are already on"
        return
    fi
    if ! ask_yes 'Install security updates automatically every day?'; then
        skip "Automatic security updates"
        return
    fi
    if install_packages unattended-upgrades \
        && printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
            > /etc/apt/apt.conf.d/20auto-upgrades \
        && systemctl enable --now apt-daily.timer apt-daily-upgrade.timer; then
        done_ "Automatic security updates are on"
    else
        failed "Could not turn on automatic security updates"
    fi
}

# --- fail2ban ----------------------------------------------------------------
setup_fail2ban() {
    local config="/etc/fail2ban/jail.d/server-setup.local"
    step "FAIL2BAN"
    if timeout 10 fail2ban-client status sshd &>/dev/null; then
        skip "fail2ban is already protecting SSH"
        return
    fi
    printf 'fail2ban blocks addresses for a while after repeated failed SSH logins.\n'
    if ! ask_yes 'Install fail2ban and protect SSH?'; then
        skip "fail2ban"
        return
    fi
    if ! install_packages fail2ban python3-systemd; then
        failed "Could not install fail2ban"
        return
    fi
    # Read the journal: newer Debian versions have no /var/log/auth.log.
    printf '# Added by server-setup.sh\n[sshd]\nenabled = true\nbackend = systemd\n' > "$config"
    systemctl enable fail2ban &>/dev/null
    systemctl restart fail2ban
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if timeout 5 fail2ban-client status sshd &>/dev/null; then
            done_ "fail2ban is protecting SSH"
            return
        fi
        sleep 1
    done
    failed "fail2ban did not start protecting SSH. Check: journalctl -u fail2ban"
}

# --- Firewall ----------------------------------------------------------------
# Ports SSH uses, from its settings and from what is running now.
ssh_ports() {
    {
        sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }'
        ss -H -tlnp 2>/dev/null | awk '/"sshd"/ { n = split($4, a, ":"); print a[n] }'
        [[ -n "${SSH_CONNECTION:-}" ]] && awk '{ print $4 }' <<< "$SSH_CONNECTION"
    } | grep -xE '[0-9]+' | sort -un
}

setup_firewall() {
    local port listening
    local -a ports=() extra=()
    step "FIREWALL"
    if (( IS_PROXMOX )); then
        skip "Firewall (Proxmox has its own: set it up in the web interface)"
        return
    fi
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
        skip "The ufw firewall is already on"
        return
    fi
    if systemctl -q is-active firewalld 2>/dev/null || systemctl -q is-enabled nftables 2>/dev/null \
        || systemctl -q is-enabled netfilter-persistent 2>/dev/null; then
        skip "Firewall (another one is already in use: run server-firewall-check)"
        return
    fi

    mapfile -t ports < <(ssh_ports)
    if (( ${#ports[@]} == 0 )) && command -v sshd &>/dev/null; then
        failed "Could not tell which port SSH uses, so the firewall was not turned on"
        return
    fi

    printf 'ufw blocks all incoming connections except the ports you allow.\n'
    printf 'SSH stays allowed on port: %s\n' "${ports[*]:-none, SSH is not installed}"
    listening="$(ss -H -tuln 2>/dev/null | awk '
        $5 !~ /^(127\.|\[::1\])/ { n = split($5, a, ":"); print a[n] "/" $1 }' | sort -un | paste -sd' ' -)"
    printf 'Ports in use now:          %s\n' "${listening:-none}"
    command -v docker &>/dev/null && printf 'Ports published by Docker stay open, because Docker bypasses ufw.\n'
    if ! ask_yes 'Set up and turn on the firewall?'; then
        skip "Firewall"
        return
    fi
    while true; do
        ask 'Other ports to allow, such as 80/tcp 443/tcp (Enter for none): '
        read -r -a extra <<< "${REPLY//,/ }"
        for port in "${extra[@]}"; do
            if [[ ! "$port" =~ ^([0-9]{1,5})(/(tcp|udp))?$ ]] || (( 10#${BASH_REMATCH[1]} < 1 || 10#${BASH_REMATCH[1]} > 65535 )); then
                printf '%s is not valid. Use a form like 443/tcp.\n' "$port"
                continue 2
            fi
        done
        break
    done

    if ! install_packages ufw; then
        failed "Could not install ufw"
        return
    fi
    # Allow SSH before anything is blocked, and stop if that did not work.
    for port in "${ports[@]}"; do
        if ! ufw allow "${port}/tcp" comment 'SSH' \
            || ! ufw show added | grep -qE "^ufw allow ${port}/tcp( |$)"; then
            failed "Could not allow SSH through the firewall, so it was not turned on"
            return
        fi
    done
    for port in "${extra[@]}"; do
        ufw allow "$port" || failed "Could not allow port ${port}"
    done
    if ufw default deny incoming && ufw default allow outgoing && ufw --force enable \
        && ufw status | grep -q '^Status: active'; then
        done_ "Firewall is on. Allowed: ${ports[*]/%//tcp} ${extra[*]}"
        printf 'Keep this session open and test a new SSH login. To turn the firewall off: ufw disable\n'
    else
        ufw disable &>/dev/null
        failed "The firewall could not be turned on, so it was left off"
    fi
}

# --- Run ---------------------------------------------------------------------
printf 'This sets up the server one step at a time. Nothing changes unless you say so.\n'
(( IS_PROXMOX )) && printf 'This is a Proxmox host, so some steps are skipped.\n'

setup_timezone
setup_updates
setup_user
setup_key
setup_auto_updates
setup_fail2ban
setup_firewall

step "SUMMARY"
printf '%s\n' "${RESULTS[@]}"
[[ -f /run/reboot-required ]] && printf '\nA restart is needed to finish installing updates.\n'
printf '\nNext: once your SSH key works, run server-security-check to turn off password login.\n'
exit "$FAILED"
