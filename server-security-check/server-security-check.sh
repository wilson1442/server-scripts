#!/usr/bin/env bash
###############################################################################
# server-security-check.sh
# Prints a security report covering:
#   - SSH keys for every user, grouped by user
#   - whether SSH accepts passwords
#   - whether fail2ban is installed and running, with each jail's settings
#
# PREREQUISITES: openssh-client (ssh-keygen). Run as root.
# USAGE:         server-security-check.sh
# EXIT STATUS:   0 = no warnings, 1 = warnings found, 2 = could not run
#
# It changes no settings. Private keys are never printed, only fingerprints.
###############################################################################

# No `set -e`: one failed probe must not stop the rest of the report.
set -uo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C

if (( EUID != 0 )); then
    printf 'Error: run as root so every user'\''s keys can be read.\n' >&2
    exit 2
fi
if ! command -v ssh-keygen &>/dev/null; then
    printf 'Error: ssh-keygen not found. Install it with: apt install openssh-client\n' >&2
    exit 2
fi

declare -a ISSUES=()

section() { printf '\n=== %s ===\n' "$1"; }
ok()      { printf '[ OK ] %s\n' "$1"; }
info()    { printf '[INFO] %s\n' "$1"; }
warn()    { printf '[WARN] %s\n' "$1"; ISSUES+=("$1"); }

# Users control their key comments, so drop control characters before printing.
clean() { tr -d '\000-\010\013-\037\177'; }

# --- SSH server configuration ------------------------------------------------
# `sshd -T` prints the effective settings, including Include files and defaults.
HAS_SSHD=0
SSHD_GLOBAL=""
SSHD_ERROR=""
MADE_RUN_DIR=0

# shellcheck disable=SC2317  # called by the trap
cleanup() { (( MADE_RUN_DIR )) && rmdir /run/sshd 2>/dev/null; return 0; }
trap cleanup EXIT

if command -v sshd &>/dev/null; then
    HAS_SSHD=1
    # sshd -T needs this directory, which is missing until sshd first starts
    # (common with socket activation). Create it only for the length of the run.
    if [[ ! -d /run/sshd ]] && mkdir -m 0755 /run/sshd 2>/dev/null; then
        MADE_RUN_DIR=1
    fi
    if ! SSHD_GLOBAL="$(sshd -T 2>&1)"; then
        SSHD_ERROR="$(tail -n 1 <<< "$SSHD_GLOBAL")"
        SSHD_GLOBAL=""
    fi
fi

# Value of setting $1 in `sshd -T` output $2.
sshd_value() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' <<< "$2"; }

# Effective settings for one user, so "Match User" and "Match Group" apply.
sshd_for_user() {
    [[ -n "$SSHD_GLOBAL" ]] || return 0
    sshd -T -C "user=$1,host=unknown,addr=::" 2>/dev/null || printf '%s\n' "$SSHD_GLOBAL"
}

# How config $1 accepts passwords: "password", "keyboard-interactive" or "".
# With PAM, keyboard-interactive still prompts for the account password even
# when PasswordAuthentication is off.
password_method() {
    local kbd
    if [[ "$(sshd_value passwordauthentication "$1")" == "yes" ]]; then
        printf 'password'
        return
    fi
    kbd="$(sshd_value kbdinteractiveauthentication "$1")"
    [[ -n "$kbd" ]] || kbd="$(sshd_value challengeresponseauthentication "$1")"
    if [[ "$kbd" == "yes" && "$(sshd_value usepam "$1")" == "yes" ]]; then
        printf 'keyboard-interactive'
    fi
}

# --- SSH keys ----------------------------------------------------------------
# "256 SHA256:abc comment (ED25519)" -> "ED25519 256-bit  SHA256:abc  comment"
format_fingerprint() {
    awk '{
        type = $NF; gsub(/[()]/, "", type)
        bits = $1; fp = $2; $1 = $2 = $NF = ""
        gsub(/^ +| +$/, "")
        printf "%s %s-bit  %s  %s\n", type, bits, fp, ($0 == "" ? "(no comment)" : $0)
    }' <<< "$1"
}

KEY_RE='^(.*[[:space:]])?((ssh|ecdsa|sk-ssh|sk-ecdsa)-[A-Za-z0-9@.-]+[[:space:]]+AAAA.*)$'

list_authorized_keys() {
    local file="$1" line options key fp invalid=0
    printf '  Can log in with (%s):\n' "$file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ "$line" =~ $KEY_RE ]]; then
            options="${BASH_REMATCH[1]}"
            key="${BASH_REMATCH[2]}"
            if fp="$(ssh-keygen -lf /dev/stdin <<< "$key" 2>/dev/null)"; then
                printf '    - %s\n' "$(format_fingerprint "$fp" | clean)"
                options="$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<< "$options" | clean)"
                [[ -n "$options" ]] && printf '        options: %s\n' "$options"
                (( KEY_COUNT += 1 ))
                continue
            fi
        fi
        (( invalid += 1 ))
    done < "$file"
    # Do not print these lines: the file could be a link to something private.
    (( invalid )) && printf '    - %d line(s) that are not valid keys\n' "$invalid"
}

list_private_keys() {
    local dir="$1" file fp shown=0
    for file in "$dir"/*; do
        [[ -f "$file" && -r "$file" ]] || continue
        head -n 1 "$file" 2>/dev/null | tr -d '\0' | grep -q 'PRIVATE KEY' || continue
        (( shown )) || printf '  Private keys stored in %s:\n' "$dir"
        shown=1
        if fp="$(ssh-keygen -lf "$file" 2>/dev/null </dev/null)"; then
            fp="$(format_fingerprint "$fp")"
        else
            fp="(fingerprint unavailable)"
        fi
        printf '    - %s: %s\n' "${file##*/}" "$fp" | clean
    done
}

section "SSH KEYS BY USER"

KEY_COUNT=0
declare -a NO_KEYS=() PASSWORD_USERS=()
GLOBAL_METHOD="$(password_method "$SSHD_GLOBAL")"

while IFS=: read -r user _ uid _ _ home shell; do
    config="$(sshd_for_user "$user")"

    can_login=1
    [[ "$shell" =~ (nologin|false|sync|shutdown|halt)$ ]] && can_login=0

    if (( can_login )) && [[ -z "$GLOBAL_METHOD" && -n "$(password_method "$config")" ]]; then
        PASSWORD_USERS+=("$user")
    fi

    patterns="$(sshd_value authorizedkeysfile "$config")"
    [[ -n "$patterns" ]] || patterns=".ssh/authorized_keys .ssh/authorized_keys2"

    before=$KEY_COUNT
    read -r -a pattern_list <<< "$patterns"
    user_file="$(mktemp)" || exit 2
    for path in "${pattern_list[@]}"; do
        [[ "$path" == "none" ]] && continue
        path="${path//%h/"$home"}"
        path="${path//%u/"$user"}"
        path="${path//%U/"$uid"}"
        path="${path//%%/%}"
        [[ "$path" == /* ]] || path="${home%/}/$path"
        # Written to a file, not $(...), so KEY_COUNT survives.
        [[ -f "$path" && -s "$path" ]] && list_authorized_keys "$path" >> "$user_file"
    done
    list_private_keys "${home%/}/.ssh" >> "$user_file"
    output="$(< "$user_file")"
    rm -f "$user_file"

    if [[ -n "$output" ]]; then
        printf '\n%s (uid %s, shell %s): %d login key(s)\n%s\n' \
            "$user" "$uid" "${shell:-none}" "$(( KEY_COUNT - before ))" "$output"
    elif (( can_login )); then
        NO_KEYS+=("$user")
    fi
done < <(getent passwd | sort -t: -k3,3n)

printf '\nTotal login keys: %d\n' "$KEY_COUNT"
(( ${#NO_KEYS[@]} )) && printf 'Login users with no keys: %s\n' "${NO_KEYS[*]}"

for setting in authorizedkeyscommand trustedusercakeys; do
    value="$(sshd_value "$setting" "$SSHD_GLOBAL")"
    if [[ -n "$value" && "$value" != "none" ]]; then
        info "sshd also accepts keys through ${setting} (${value}), which are not listed here"
    fi
done

# --- Password authentication -------------------------------------------------
section "SSH PASSWORD AUTHENTICATION"

if (( ! HAS_SSHD )); then
    info "OpenSSH server is not installed"
elif [[ -z "$SSHD_GLOBAL" ]]; then
    warn "Could not read the SSH server settings: ${SSHD_ERROR}"
else
    case "$GLOBAL_METHOD" in
        password)
            warn "SSH password authentication is ON" ;;
        keyboard-interactive)
            warn "SSH still accepts passwords: PasswordAuthentication is off, but KbdInteractiveAuthentication is on" ;;
        *)
            if (( ${#PASSWORD_USERS[@]} )); then
                warn "SSH password authentication is OFF by default but ON for: ${PASSWORD_USERS[*]}"
            else
                ok "SSH password authentication is OFF"
            fi ;;
    esac
    root_login="$(sshd_value permitrootlogin "$SSHD_GLOBAL")"
    # sshd -T prints the old name for this value.
    [[ "$root_login" == "without-password" ]] && root_login="prohibit-password (keys only)"
    info "PermitRootLogin: ${root_login}"

    if grep -RhsiE '^[[:space:]]*Match[[:space:]].*(address|host|localport)' \
        /etc/ssh/sshd_config /etc/ssh/sshd_config.d | grep -q .; then
        info "sshd_config has Match rules based on address, host, or port; those connections may behave differently"
    fi
fi

# --- fail2ban ----------------------------------------------------------------
section "FAIL2BAN"

# First line of a setting, or "unknown".
jail_get() {
    local value
    value="$(fail2ban-client get "$@" 2>/dev/null | head -n 1)"
    printf '%s' "${value:-unknown}"
}

# Join the "|- item" / "`- item" lines of a setting, or "none".
jail_list() {
    local value
    value="$(fail2ban-client get "$@" 2>/dev/null \
        | sed -n 's/^[|`]-[[:space:]]*//p' | paste -sd, - | sed 's/,/, /g')"
    printf '%s' "${value:-none}"
}

duration() {
    local s="$1"
    if [[ "$s" == -* ]]; then printf 'permanent'
    elif [[ ! "$s" =~ ^[0-9]+$ ]]; then printf '%s' "$s"
    elif (( s >= 86400 && s % 86400 == 0 )); then printf '%dd' $(( s / 86400 ))
    elif (( s >= 3600 && s % 3600 == 0 )); then printf '%dh' $(( s / 3600 ))
    elif (( s >= 60 && s % 60 == 0 )); then printf '%dm' $(( s / 60 ))
    else printf '%ds' "$s"
    fi
}

show_jail() {
    local jail="$1" status actions action port files
    status="$(fail2ban-client status "$jail" 2>/dev/null)"
    actions="$(fail2ban-client get "$jail" actions 2>/dev/null | tail -n +2 | paste -sd' ' -)"
    files="$(grep -lsF "[${jail}]" /etc/fail2ban/jail.conf /etc/fail2ban/jail.d/*.conf \
        /etc/fail2ban/jail.local /etc/fail2ban/jail.d/*.local | paste -sd' ' -)"

    printf '\n%s\n' "$jail"
    printf '  Max retries:  %s\n' "$(jail_get "$jail" maxretry)"
    printf '  Find time:    %s\n' "$(duration "$(jail_get "$jail" findtime)")"
    printf '  Ban time:     %s\n' "$(duration "$(jail_get "$jail" bantime)")"
    [[ "$(jail_get "$jail" bantime.increment)" == "True" ]] \
        && printf '  Repeat bans:  get longer each time\n'
    printf '  Log files:    %s\n' "$(jail_list "$jail" logpath)"
    printf '  Journal:      %s\n' "$(jail_list "$jail" journalmatch)"
    printf '  Ignored IPs:  %s\n' "$(jail_list "$jail" ignoreip)"
    printf '  Actions:      %s\n' "${actions:-none}"
    for action in ${actions//,/ }; do
        port="$(fail2ban-client get "$jail" action "$action" port 2>/dev/null)" \
            && printf '  Ports:        %s (%s)\n' "$port" "$action"
    done
    printf '  Banned:       %s now, %s total\n' \
        "$(sed -n 's/.*Currently banned:[[:space:]]*//p' <<< "$status")" \
        "$(sed -n 's/.*Total banned:[[:space:]]*//p' <<< "$status")"
    printf '  Defined in:   %s\n' "${files:-unknown}"
}

if ! command -v fail2ban-client &>/dev/null; then
    warn "fail2ban is NOT installed (install it with: apt install fail2ban)"
elif ! fail2ban-client ping &>/dev/null; then
    warn "fail2ban is installed but NOT running (check: systemctl status fail2ban)"
else
    ok "fail2ban is installed and running"
    jails="$(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr -d ',')"
    read -r -a jail_names <<< "$jails"
    if (( ${#jail_names[@]} == 0 )); then
        warn "fail2ban has no active jails"
    else
        info "Active jails (${#jail_names[@]}): ${jail_names[*]}"
        if (( HAS_SSHD )) && [[ " ${jail_names[*]} " != *" ssh"* ]]; then
            warn "fail2ban has no jail protecting SSH"
        fi
        for jail in "${jail_names[@]}"; do
            show_jail "$jail"
        done
    fi
fi

# --- Summary -----------------------------------------------------------------
section "SUMMARY: $(hostname -s 2>/dev/null || uname -n)"

if (( ${#ISSUES[@]} == 0 )); then
    ok "No warnings"
    exit 0
fi
for issue in "${ISSUES[@]}"; do
    printf '[WARN] %s\n' "$issue"
done
exit 1
