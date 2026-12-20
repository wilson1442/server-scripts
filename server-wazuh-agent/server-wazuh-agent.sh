#!/usr/bin/env bash
###############################################################################
# server-wazuh-agent.sh
# Installs the Wazuh 4 agent and enrolls it with your Wazuh manager. Asks for:
#   manager host name or IP address, deploy key, and agent groups
#
# PREREQUISITES: Ubuntu, Debian, or Proxmox (apt). Run as root in a terminal.
#                The manager must accept TCP ports 1514 and 1515 from this server.
# USAGE:         server-wazuh-agent.sh
# EXIT STATUS:   0 = finished or cancelled, 1 = a step failed, 2 = could not run
#
# The deploy key is never shown, logged, or passed on a command line.
# Safe to run again: an enrolled agent is left alone unless you say yes, and its
# old settings are put back if the new ones do not work.
###############################################################################

# No `set -e`: each step reports its own failure.
set -uo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

WAZUH_DIR="/var/ossec"
CONF="${WAZUH_DIR}/etc/ossec.conf"
KEYS="${WAZUH_DIR}/etc/client.keys"
PASS_FILE="${WAZUH_DIR}/etc/authd.pass"
STATE_FILE="${WAZUH_DIR}/var/run/wazuh-agentd.state"

REPO_URL="https://packages.wazuh.com/4.x/apt/"
REPO_FILE="/etc/apt/sources.list.d/wazuh-4.list"
KEY_URL="https://packages.wazuh.com/key/GPG-KEY-WAZUH"
KEYRING="/usr/share/keyrings/wazuh.gpg"
# Wazuh's package signing key. A key with any other fingerprint is refused.
KEY_FINGERPRINT="0DCFCA5547B19D2A6099506096B3EE5F29111145"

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

BOLD="" RED="" GREEN="" YELLOW="" RESET=""
if [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    BOLD=$'\033[1m' RED=$'\033[1;31m' GREEN=$'\033[1;32m' YELLOW=$'\033[1;33m' RESET=$'\033[0m'
fi

step()  { printf '\n%s=== %s ===%s\n' "$BOLD" "$1" "$RESET"; }
good()  { printf '%s[DONE] %s%s\n' "$GREEN" "$1" "$RESET"; }
warn()  { printf '%s[WARN] %s%s\n' "$YELLOW" "$1" "$RESET"; }
fail()  { printf '%s[FAIL] %s%s\n' "$RED" "$1" "$RESET" >&2; }
limit() { timeout --foreground -k 2 "$@"; }

# Ctrl+D at any question stops the script.
ask() { read -r -p "$1" REPLY || { printf '\nStopped.\n'; exit 1; }; }
ask_yes() {
    ask "$1 (y/N) "
    [[ "${REPLY,,}" =~ ^(y|yes)$ ]]
}

is_installed() { [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" == "installed" ]]; }
agent_version() { dpkg-query -W -f='${Version}' wazuh-agent 2>/dev/null | cut -d- -f1; }
# Keeps existing configuration files instead of stopping to ask about them.
apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get -y -q -o DPkg::Lock::Timeout=60 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install "$@"
}

# --- Agent service -----------------------------------------------------------
has_systemd() { [[ -d /run/systemd/system ]]; }
stop_agent() {
    if has_systemd; then
        limit 60 systemctl stop wazuh-agent &>/dev/null
    else
        limit 60 "${WAZUH_DIR}/bin/wazuh-control" stop &>/dev/null
    fi
}
start_agent() {
    if has_systemd; then
        systemctl daemon-reload && systemctl enable --quiet wazuh-agent \
            && limit 90 systemctl restart wazuh-agent
    else
        limit 90 "${WAZUH_DIR}/bin/wazuh-control" restart &>/dev/null
    fi
}
connection_state() { sed -n "s/^status='\(.*\)'.*/\1/p" "$STATE_FILE" 2>/dev/null; }

# --- Questions ---------------------------------------------------------------
port_open() {
    # shellcheck disable=SC2016  # the inner shell expands these
    limit 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null
}

# Sets MANAGER to an address that answers on the enrollment port.
MANAGER=""
ask_manager() {
    local answer
    while true; do
        ask "Wazuh manager host name or IP address${MANAGER:+ [${MANAGER}]}: "
        answer="${REPLY//[[:space:]]/}"
        answer="${answer:-$MANAGER}"
        if [[ ! "$answer" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && ! "$answer" =~ ^[0-9A-Fa-f:]*:[0-9A-Fa-f:]+$ ]]; then
            printf 'Enter only a host name or an IP address, without https:// or a port.\n'
            continue
        fi
        MANAGER="$answer"
        if ! limit 10 getent ahosts "$MANAGER" >/dev/null; then
            warn "This server cannot look up ${MANAGER}. Check the spelling and DNS"
        elif port_open "$MANAGER" 1515; then
            port_open "$MANAGER" 1514 \
                || warn "${MANAGER} does not answer on TCP port 1514, which the agent sends its data to"
            return
        elif port_open "$MANAGER" 1517; then
            warn "${MANAGER} answers only on the Wazuh 5 port, 1517"
            printf 'Wazuh 5 uses enrollment tokens, which this script does not support. Either open\n'
            printf 'TCP ports 1514 and 1515 for Wazuh 4 agents, or use the install command shown in\n'
            printf 'the Wazuh dashboard.\n'
        else
            warn "${MANAGER} does not answer on TCP port 1515, which is used to enroll agents"
            printf 'Check that the manager is running and its firewall allows TCP 1514 and 1515 from\nthis server.\n'
        fi
        printf 'Press Enter to try again, enter another address, or press Ctrl+D to stop.\n'
    done
}

DEPLOY_KEY=""
ask_deploy_key() {
    printf '\nThe deploy key is the enrollment password set on the manager, which keeps it in\n'
    printf '%s. It stays hidden as you type or paste it.\n' "$PASS_FILE"
    read -r -s -p 'Deploy key (Enter if the manager does not use one): ' DEPLOY_KEY \
        || { printf '\nStopped.\n'; exit 1; }
    printf '\n'
    DEPLOY_KEY="${DEPLOY_KEY%$'\r'}"
    if [[ -n "$DEPLOY_KEY" ]]; then
        printf 'Received %d characters.\n' "${#DEPLOY_KEY}"
    else
        printf 'No deploy key will be used.\n'
    fi
}

GROUPS_LIST=""
ask_groups() {
    printf '\nGroups decide which settings the manager gives this agent. They must already\n'
    printf 'exist on the manager.\n'
    while true; do
        ask 'Groups, separated by commas (Enter for "default"): '
        GROUPS_LIST="$(sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]*,[[:space:]]*/,/g' <<< "$REPLY")"
        GROUPS_LIST="${GROUPS_LIST:-default}"
        [[ "$GROUPS_LIST" =~ ^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$ ]] && return
        printf 'Group names can have letters, numbers, dots, dashes, and underscores.\n'
    done
}

# --- Install -----------------------------------------------------------------
add_repository() {
    local work fingerprint
    if grep -rhsE '^[[:space:]]*(deb|URIs:)' /etc/apt/sources.list /etc/apt/sources.list.d \
        | grep -q 'packages\.wazuh\.com/4\.x/apt'; then
        return 0
    fi
    work="$(mktemp -d)" || return 1
    if ! curl -fsS --connect-timeout 10 --max-time 60 "$KEY_URL" -o "${work}/key.asc"; then
        fail "Could not download Wazuh's signing key"
        rm -rf "$work"
        return 1
    fi
    fingerprint="$(gpg --homedir "$work" --batch --show-keys --with-colons "${work}/key.asc" 2>/dev/null \
        | awk -F: '$1 == "pub" { keys++ } $1 == "fpr" && !fpr { fpr = $10 } END { if (keys == 1) print fpr }')"
    if [[ "$fingerprint" != "$KEY_FINGERPRINT" ]]; then
        fail "The signing key is not the one expected from Wazuh, so it was not trusted"
        rm -rf "$work"
        return 1
    fi
    if ! gpg --homedir "$work" --batch --yes --dearmor -o "${work}/key.gpg" "${work}/key.asc" \
        || ! install -m 0644 "${work}/key.gpg" "$KEYRING"; then
        fail "Could not save Wazuh's signing key"
        rm -rf "$work"
        return 1
    fi
    rm -rf "$work"
    printf 'deb [signed-by=%s] %s stable main\n' "$KEYRING" "$REPO_URL" > "$REPO_FILE" || return 1
    chmod 0644 "$REPO_FILE"
}

# package_for [VERSION]: the newest 4.x package, or the one for VERSION.
package_for() {
    apt-cache madison wazuh-agent 2>/dev/null | awk -v want="${1:-}" '
        $3 ~ /^4\./ && (want == "" || index($3, want "-") == 1) { print $3; exit }'
}

install_agent() {
    local package
    local -a tools=()
    for package in curl gnupg ca-certificates; do
        is_installed "$package" || tools+=("$package")
    done
    if (( ${#tools[@]} )); then
        apt-get -q -o DPkg::Lock::Timeout=60 update
        apt_install "${tools[@]}" || { fail "Could not install ${tools[*]}"; return 1; }
    fi
    add_repository || return 1
    apt-get -q -o DPkg::Lock::Timeout=60 update \
        || warn "Some package lists could not be refreshed. Trying anyway"
    package="$(package_for)"
    if [[ -z "$package" ]]; then
        fail "No Wazuh 4 agent was found for this server"
        return 1
    fi
    apt_install "wazuh-agent=${package}" || { fail "Could not install the Wazuh agent"; return 1; }
    good "Installed Wazuh agent $(agent_version)"
}

# --- Configure and enroll ----------------------------------------------------
# Writes the manager and groups into the agent's <client> section, and saves the
# deploy key where the agent looks for it.
configure_agent() {
    local new="${CONF}.new-setup"
    ( umask 077; awk -v manager="$MANAGER" -v groups="$GROUPS_LIST" '
        /<client>/ && !done {
            print
            print "    <server>"
            print "      <address>" manager "</address>"
            print "      <port>1514</port>"
            print "      <protocol>tcp</protocol>"
            print "    </server>"
            print "    <enrollment>"
            print "      <enabled>yes</enabled>"
            print "      <groups>" groups "</groups>"
            print "    </enrollment>"
            done = client = 1
            next
        }
        client && /<\/client>/ { client = 0 }
        client && /<(server|enrollment)>/ { skip = 1 }
        !skip { print }
        /<\/(server|enrollment)>/ { skip = 0 }
        END { exit !(done && !client && !skip) }
    ' "$CONF" > "$new" ) && cat "$new" > "$CONF"
    local status=$?
    rm -f "$new"
    (( status == 0 )) || { fail "Could not update ${CONF}"; return 1; }

    if [[ -n "$DEPLOY_KEY" ]]; then
        if ! ( umask 077; printf '%s\n' "$DEPLOY_KEY" > "$PASS_FILE" ) \
            || ! chown root:wazuh "$PASS_FILE" || ! chmod 0640 "$PASS_FILE"; then
            fail "Could not save the deploy key"
            return 1
        fi
    else
        rm -f "$PASS_FILE"
    fi
}

# Asks the manager for this agent's own key. Returns 3 if the agent is too new.
enroll_agent() {
    local output status reason
    : > "$KEYS" && chown root:wazuh "$KEYS" && chmod 0640 "$KEYS"
    output="$(limit 60 "${WAZUH_DIR}/bin/agent-auth" -m "$MANAGER" -G "$GROUPS_LIST" 2>&1)"
    status=$?
    if (( status == 0 )) && [[ -s "$KEYS" ]]; then
        good "Enrolled with ${MANAGER} as \"$(awk '{print $2; exit}' "$KEYS")\""
        return 0
    fi
    reason="$(grep -E 'ERROR|WARNING' <<< "$output" | sed -E 's/^.*(ERROR|WARNING): //' | tail -n 3)"
    fail "The manager did not enroll this server"
    printf '%s\n' "${reason:-No reason was given. agent-auth ended with status ${status}.}" | sed 's/^/       /' >&2
    case "${reason,,}" in
        *version*lower*)
            return 3 ;;
        *"invalid agent name"*)
            printf 'The manager refused the name "%s". It must not match the manager'\''s own host name.\n' "$(hostname)" ;;
        *password*)
            printf 'Check the deploy key. It must match %s on the manager.\n' "$PASS_FILE" ;;
        *group*)
            printf 'Create the group on the manager first, or check its spelling.\n' ;;
        *duplicate*)
            printf 'The manager already has an agent with this name. If it is an old entry for this\n'
            printf 'server, remove it on the manager and run this again.\n' ;;
    esac
    return 1
}

# An agent cannot be newer than its manager. Offers to install the version that
# matches. Only used on an agent that is not enrolled yet.
match_manager_version() {
    local package
    printf '\nAn agent cannot be newer than its manager, and this one is version %s.\n' "$(agent_version)"
    printf 'The manager version is shown in the Wazuh dashboard under Help > About, or by\n'
    printf 'running this on the manager: /var/ossec/bin/wazuh-control info -v\n'
    printf 'The agent will be removed and installed again in that version, with default settings.\n'
    while true; do
        ask 'Manager version, such as 4.9.2 (Enter to stop): '
        [[ -n "$REPLY" ]] || return 1
        REPLY="${REPLY#v}"
        if [[ ! "$REPLY" =~ ^4\.[0-9]+\.[0-9]+$ ]]; then
            printf 'Enter a Wazuh 4 version with three numbers.\n'
            continue
        fi
        package="$(package_for "$REPLY")"
        [[ -n "$package" ]] && break
        printf 'There is no agent package for version %s.\n' "$REPLY"
    done
    # Wazuh's package fails when it is downgraded in place, so start clean.
    stop_agent
    apt-mark unhold wazuh-agent &>/dev/null
    if ! DEBIAN_FRONTEND=noninteractive apt-get -y -q -o DPkg::Lock::Timeout=60 purge wazuh-agent \
        || ! apt_install "wazuh-agent=${package}"; then
        fail "Could not install Wazuh agent ${REPLY}"
        return 1
    fi
    good "Installed Wazuh agent $(agent_version)"
}

# The agent reports "connected" once the manager has accepted it.
wait_for_connection() {
    local i
    printf 'Waiting up to 60 seconds for the agent to connect'
    for (( i = 0; i < 30; i++ )); do
        if [[ "$(connection_state)" == "connected" ]]; then
            printf '\n'
            return 0
        fi
        printf '.'
        sleep 2
    done
    printf '\n'
    return 1
}

# --- Going back to the old settings ------------------------------------------
BACKUP=""
save_settings() {
    BACKUP="$(mktemp -d "${WAZUH_DIR}/etc/before-setup.XXXXXX")" || return 1
    local file
    for file in "$CONF" "$KEYS" "$PASS_FILE"; do
        [[ ! -e "$file" ]] || cp -p "$file" "$BACKUP/" || return 1
    done
}
restore_settings() {
    local file name
    [[ -n "$BACKUP" ]] || return 0
    stop_agent
    for file in "$CONF" "$KEYS" "$PASS_FILE"; do
        name="${file##*/}"
        if [[ -e "${BACKUP}/${name}" ]]; then cp -p "${BACKUP}/${name}" "$file"; else rm -f "$file"; fi
    done
    rm -rf "$BACKUP"
    BACKUP=""
    if start_agent; then
        printf 'The old settings were put back and the agent was restarted.\n'
    else
        fail "The old settings were put back, but the agent did not start"
    fi
}

# Ends a failed run, leaving a working agent as it was before.
give_up() {
    trap - INT TERM
    if (( ENROLLED )); then
        restore_settings
    else
        printf 'This server is not connected to the manager. Run this again to try other details.\n'
    fi
    exit 1
}

# --- Main --------------------------------------------------------------------
if is_installed wazuh-manager; then
    fail "This server is a Wazuh manager. It already monitors itself, and installing the agent would remove the manager"
    exit 2
fi

INSTALLED=0 ENROLLED=0
is_installed wazuh-agent && INSTALLED=1

step "WAZUH AGENT"
cat <<'EOF2'
The Wazuh agent runs in the background and sends this server's security events,
logs, file changes, and list of installed software to your Wazuh manager.

You will be asked for:
  1. The manager's host name or IP address
  2. The deploy key, if your manager uses one
  3. The groups this server belongs to

Nothing is changed until you confirm at the end.
EOF2

if (( INSTALLED )); then
    version="$(agent_version)"
    if [[ "$version" != 4.* ]]; then
        printf '\n'
        fail "Wazuh agent ${version} is installed. This script supports version 4 only"
        exit 2
    fi
    if [[ -s "$KEYS" ]]; then
        ENROLLED=1
        state="$(connection_state)"
        printf '\nWazuh agent %s is already installed and enrolled.\n' "$version"
        printf '  Manager:     %s\n' "$(sed -n 's/.*<address>\(.*\)<\/address>.*/\1/p' "$CONF" | paste -sd ' ')"
        printf '  Connection:  %s\n\n' "${state:-not running}"
        if ! ask_yes 'Enroll it again with new details?'; then
            printf 'Nothing was changed.\n'
            exit 0
        fi
    else
        printf '\nWazuh agent %s is installed but not enrolled yet.\n' "$version"
    fi
fi

step "DETAILS"
ask_manager
ask_deploy_key
ask_groups

step "CONFIRM"
printf '  Manager:     %s\n' "$MANAGER"
printf '  Deploy key:  %s\n' "$([[ -n "$DEPLOY_KEY" ]] && echo 'entered' || echo 'none')"
printf '  Groups:      %s\n' "${GROUPS_LIST//,/, }"
printf '  Agent name:  %s\n\n' "$(hostname)"
printf 'Answering yes will:\n'
if (( ! INSTALLED )); then
    printf '  - Add the Wazuh 4 package repository and its signing key\n'
    printf '  - Install the wazuh-agent package in %s\n' "$WAZUH_DIR"
    printf '  - Hold the package, so updates cannot make it newer than your manager\n'
fi
(( ENROLLED )) && printf '  - Replace the current enrollment, or keep it if the new one fails\n'
printf '  - Enroll this server with the manager\n'
printf '  - Start the agent now and each time the server starts\n\n'
if ! ask_yes 'Continue?'; then
    printf 'Nothing was changed.\n'
    exit 0
fi

if (( ! INSTALLED )); then
    step "INSTALL"
    install_agent || exit 1
fi

step "ENROLL"
if (( ENROLLED )); then
    if ! save_settings; then
        fail "Could not back up the current settings, so nothing was changed"
        [[ -n "$BACKUP" ]] && rm -rf "$BACKUP"
        exit 1
    fi
    trap 'printf "\nStopped.\n"; give_up' INT TERM
    stop_agent
fi
configure_agent || give_up
enroll_agent
status=$?
if (( status == 3 && ! ENROLLED )); then
    if match_manager_version && configure_agent; then
        enroll_agent
        status=$?
    fi
elif (( status == 3 )); then
    printf 'The agent is version %s, which is newer than the manager. Update the manager first.\n' "$(agent_version)"
fi
(( status == 0 )) || give_up

if (( ! ENROLLED )); then
    apt-mark hold wazuh-agent >/dev/null \
        || warn "Could not hold the package. Do not update it past your manager's version"
fi

rm -f "$STATE_FILE"
if ! start_agent; then
    fail "The agent did not start. See ${WAZUH_DIR}/logs/ossec.log"
    give_up
fi
if ! wait_for_connection; then
    fail "The agent started but has not connected to ${MANAGER}"
    printf 'Check that the manager allows TCP port 1514 from this server. Recent messages:\n' >&2
    grep -E 'ERROR|WARNING' "${WAZUH_DIR}/logs/ossec.log" 2>/dev/null | tail -n 3 | sed 's/^/  /' >&2
    if (( ENROLLED )); then give_up; fi
    printf 'The agent keeps trying, so it will connect once the manager can be reached.\n'
    exit 1
fi
trap - INT TERM
[[ -n "$BACKUP" ]] && rm -rf "$BACKUP"
good "Connected to ${MANAGER}"

step "FINISHED"
printf '  Version:   %s\n' "$(agent_version)"
printf '  Settings:  %s\n' "$CONF"
printf '  Log:       %s/logs/ossec.log\n' "$WAZUH_DIR"
printf '\nThis server now appears in the Wazuh dashboard as "%s".\n' "$(awk '{print $2; exit}' "$KEYS")"
if (( ! ENROLLED )); then
    printf '\nThe package is held. To update it after you update the manager, run:\n'
    printf '  apt-mark unhold wazuh-agent && apt update && apt install --only-upgrade wazuh-agent\n'
    printf '  apt-mark hold wazuh-agent\n'
fi
exit 0
