#!/usr/bin/env bash
###############################################################################
# server-security-check.sh
# Prints a security report covering:
#   - SSH keys for every user, grouped by user, with dates
#   - whether SSH accepts passwords
#   - whether fail2ban is installed and running, with each jail's settings
#
# PREREQUISITES: openssh-client (ssh-keygen). Run as root.
# USAGE:         server-security-check.sh
# EXIT STATUS:   0 = no warnings, 1 = warnings found, 2 = could not run
#
# It only reads settings, with one exception: if SSH accepts passwords and the
# script is run in a terminal, it offers to turn them off. Nothing changes unless
# you answer yes. Private keys are never printed, only fingerprints.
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

# Color only in a terminal, so logs stay plain. NO_COLOR=1 turns it off.
ALERT="" RED="" GREEN="" YELLOW="" RESET=""
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    ALERT=$'\033[1;97;41m'  # bold white on red
    RED=$'\033[1;31m'
    GREEN=$'\033[1;32m'
    YELLOW=$'\033[1;33m'
    RESET=$'\033[0m'
fi

section() { printf '\n=== %s ===\n' "$1"; }
ok()      { printf '[ OK ] %s\n' "$1"; }
info()    { printf '[INFO] %s\n' "$1"; }
warn()    { printf '[WARN] %s\n' "$1"; ISSUES+=("$1"); }

# The password login result stands out: green when off, red when on. Red
# warnings are red again in the summary.
declare -a RED_ISSUES=()
ok_green() { printf '%s[ OK ] %s%s\n' "$GREEN" "$1" "$RESET"; }
warn_red() { printf '%s[WARN] %s%s\n' "$RED" "$1" "$RESET"; ISSUES+=("$1"); RED_ISSUES+=("$1"); }

# Runs a command with a time limit in seconds, so one stuck service cannot hang
# the report. Exit status is 124 or 137 if it ran out of time.
limit() { timeout --foreground -k 2 "$@"; }
timed_out() { [[ "$1" == 124 || "$1" == 137 ]]; }

# Says what is happening during slow steps, only when someone is watching.
progress() { if [[ -t 1 ]]; then printf '... %s\n' "$1"; fi; }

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
    if ! SSHD_GLOBAL="$(limit 10 sshd -T 2>&1)"; then
        SSHD_ERROR="$(tail -n 1 <<< "$SSHD_GLOBAL")"
        SSHD_ERROR="${SSHD_ERROR:-sshd -T failed or did not respond}"
        SSHD_GLOBAL=""
    fi
fi

# Value of setting $1 in `sshd -T` output $2.
sshd_value() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' <<< "$2"; }

# Settings differ between users only if the configuration has a Match rule, or
# includes a file from somewhere this cannot look.
HAS_MATCH=0
if grep -RqsiE '^[[:space:]]*Match[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d \
    || grep -RhsiE '^[[:space:]]*Include[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d \
        | grep -qvE '[[:space:]]"?(/etc/ssh/)?sshd_config\.d/\*\.conf"?[[:space:]]*$'; then
    HAS_MATCH=1
fi

# Effective settings for one user, so "Match User" and "Match Group" apply.
# Asking sshd once per user is slow on servers with thousands of directory
# users, so it is skipped when there are no Match rules and stops after
# USER_LOOKUP_LIMIT seconds in total.
USER_LOOKUP_LIMIT=60
USER_LOOKUP_STOPPED=0
sshd_for_user() {
    [[ -n "$SSHD_GLOBAL" ]] || return 0
    if (( HAS_MATCH && SECONDS - USER_LOOKUP_START <= USER_LOOKUP_LIMIT )); then
        limit 10 sshd -T -C "user=$1,host=unknown,addr=::" 2>/dev/null && return 0
    fi
    printf '%s\n' "$SSHD_GLOBAL"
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
# Table rows are fields joined by SEP, a character that clean() removes from
# anything a user could have written.
SEP=$'\037'
declare -a LOGIN_ROWS=() PRIVATE_ROWS=() KEY_NOTES=()

# Splits "256 SHA256:abc comment (ED25519)" into KEY_TYPE, KEY_FP, KEY_COMMENT.
parse_fingerprint() {
    local line bits
    line="$(clean <<< "$1" | tr '\t' ' ')"
    KEY_TYPE="${line##*\(}"
    read -r bits KEY_FP KEY_COMMENT <<< "${line% (*}"
    KEY_TYPE="${KEY_TYPE%)}"
    # ED25519 keys are always 256-bit, so only show the size of other types.
    [[ "$KEY_TYPE" == ED25519* ]] || KEY_TYPE+=" ${bits}"
    [[ "$KEY_COMMENT" == "no comment" ]] && KEY_COMMENT="-"
    return 0
}

shorten() {
    if (( ${#1} > $2 )); then printf '%s...' "${1:0:$(( $2 - 3 ))}"; else printf '%s' "$1"; fi
}

# print_table HEADER_ROW ROW... The first column is the user, shown once per
# group. The third (comment or file) and last (fingerprint) are shortened if the
# terminal is too narrow.
print_table() {
    local -a widths=() cells=()
    local row i last total=1 columns=0 rule="" line previous="" cell col min cut
    for row in "$@"; do
        IFS="$SEP" read -r -a cells <<< "$row"
        for i in "${!cells[@]}"; do
            (( ${#cells[i]} > ${widths[i]:-0} )) && widths[i]=${#cells[i]}
        done
    done
    last=$(( ${#widths[@]} - 1 ))
    for i in "${widths[@]}"; do (( total += i + 3 )); done

    [[ -t 1 ]] && columns="$(stty size 2>/dev/null < /dev/tty | cut -d' ' -f2)"
    if (( ${columns:-0} > 0 )); then
        # Each pair is a column and the width to stop shrinking it at.
        while read -r col min; do
            cut=$(( total - columns ))
            (( cut > widths[col] - min )) && cut=$(( widths[col] - min ))
            (( cut > 0 )) && (( widths[col] -= cut, total -= cut ))
        done <<< "${last} 20"$'\n'"2 10"$'\n'"${last} 14"
    fi

    for i in "${widths[@]}"; do
        printf -v line '%*s' "$(( i + 2 ))" ''
        rule+="+${line// /-}"
    done
    rule+="+"

    for row in "$@"; do
        IFS="$SEP" read -r -a cells <<< "$row"
        [[ "${cells[0]}" != "$previous" ]] && printf '%s\n' "$rule"
        line=""
        for i in "${!cells[@]}"; do
            cell="${cells[i]}"
            (( i == 0 )) && [[ "$cell" == "$previous" ]] && cell=""
            cell="$(shorten "$cell" "${widths[i]}")"
            printf -v cell '| %-*s ' "${widths[i]}" "$cell"
            line+="$cell"
        done
        printf '%s|\n' "$line"
        previous="${cells[0]}"
    done
    printf '%s\n' "$rule"
}

file_date() { stat -L -c %y "$1" 2>/dev/null | cut -c1-10; }

# Last login per user and key, from the journal. _COMM is set by the system, so
# other users cannot fake these entries. Big journals can take minutes to read, so
# read newest first and stop at the limit: the latest logins are found either way.
JOURNAL_LIMIT=20
declare -A LAST_USED=()
LOG_START=""
JOURNAL_PARTIAL=0

read_journal() {
    local logins status log_date log_user log_fp
    command -v journalctl &>/dev/null || return 0
    progress "Reading SSH logins from the system journal (up to ${JOURNAL_LIMIT} seconds)"
    LOG_START="$(limit 5 journalctl -q --no-pager -o short-iso 2>/dev/null | head -n 1 | cut -c1-10)"
    logins="$(limit "$JOURNAL_LIMIT" journalctl -q --no-pager -r -o short-iso _COMM=sshd _COMM=sshd-session 2>/dev/null \
        | sed -nE 's/^([0-9-]{10})T.*: Accepted publickey for ([^ ]+) from .* (SHA256:[^ ]+).*$/\1 \2 \3/p')"
    status=$?
    timed_out "$status" && JOURNAL_PARTIAL=1
    while read -r log_date log_user log_fp; do
        [[ -n "$log_fp" && -z "${LAST_USED["$log_user $log_fp"]:-}" ]] \
            && LAST_USED["$log_user $log_fp"]="$log_date"
    done <<< "$logins"
    return 0
}

KEY_RE='^(.*[[:space:]])?((ssh|ecdsa|sk-ssh|sk-ecdsa)-[A-Za-z0-9@.-]+[[:space:]]+AAAA.*)$'

# With StrictModes, sshd ignores a key file if it or a folder above it, up to
# the home folder, has the wrong owner or can be written to by other users.
sshd_trusts_file() {
    local path home="$3" uid="$2" owner mode
    path="$(realpath -e "$1" 2>/dev/null)" || return 1
    home="$(realpath -e "$home" 2>/dev/null)"
    while true; do
        read -r owner mode < <(stat -c '%u %a' "$path")
        [[ "$owner" == "0" || "$owner" == "$uid" ]] || return 1
        (( 8#$mode & 8#22 )) && return 1
        [[ "$path" == "$home" || "$path" == "/" ]] && return 0
        path="$(dirname "$path")"
    done
}

read_authorized_keys() {
    local file="$1" user="$2" trusted="$3" line options key fp changed invalid=0
    changed="$(file_date "$file")"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ "$line" =~ $KEY_RE ]]; then
            options="${BASH_REMATCH[1]}"
            key="${BASH_REMATCH[2]}"
            if fp="$(ssh-keygen -lf /dev/stdin <<< "$key" 2>/dev/null)"; then
                parse_fingerprint "$fp"
                LOGIN_ROWS+=("${user}${SEP}${KEY_TYPE}${SEP}$(shorten "$KEY_COMMENT" 32)${SEP}${LAST_USED["$user $KEY_FP"]:-none found}${SEP}${changed}${SEP}${KEY_FP}")
                options="$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<< "$options" | clean)"
                [[ -n "$options" ]] && KEY_NOTES+=("${user}: key ${KEY_FP} is restricted: ${options}")
                (( KEY_COUNT += 1 ))
                # A key tied to one command does not give a normal login.
                [[ "$trusted" == "0" || "$options" == *command=* ]] || (( SHELL_KEYS += 1 ))
                continue
            fi
        fi
        (( invalid += 1 ))
    done < "$file"
    # Do not print these lines: the file could be a link to something private.
    (( invalid )) && KEY_NOTES+=("${user}: ${invalid} line(s) in ${file} are not valid keys")
    return 0
}

read_private_keys() {
    local dir="$1" user="$2" file fp name
    for file in "$dir"/*; do
        [[ -f "$file" && -r "$file" ]] || continue
        head -n 1 "$file" 2>/dev/null | tr -d '\0' | grep -q 'PRIVATE KEY' || continue
        if fp="$(ssh-keygen -lf "$file" 2>/dev/null </dev/null)"; then
            parse_fingerprint "$fp"
        else
            KEY_TYPE="unknown"; KEY_FP="unavailable"
        fi
        name="$(clean <<< "${file##*/}" | tr '\n\t' '  ' | sed 's/ *$//')"
        PRIVATE_ROWS+=("${user}${SEP}${KEY_TYPE}${SEP}$(shorten "$name" 32)${SEP}$(file_date "$file")${SEP}${KEY_FP}")
    done
}

section "SSH KEYS BY USER"
read_journal
progress "Checking each user's keys"

KEY_COUNT=0
SHELL_KEYS=0
declare -a NO_KEYS=() PASSWORD_USERS=() KEY_USERS=() NO_KEY_LOGIN=()
GLOBAL_METHOD="$(password_method "$SSHD_GLOBAL")"

USER_LIST="$(limit 20 getent passwd | sort -t: -k3,3n)"
if timed_out "$?"; then
    warn "Listing users timed out, so only local users were checked"
    USER_LIST="$(sort -t: -k3,3n /etc/passwd)"
fi

USER_LOOKUP_START=$SECONDS
while IFS=: read -r user _ uid _ _ home shell; do
    config="$(sshd_for_user "$user")"
    (( HAS_MATCH && SECONDS - USER_LOOKUP_START > USER_LOOKUP_LIMIT )) && USER_LOOKUP_STOPPED=1

    can_login=1
    [[ "$shell" =~ (nologin|false|sync|shutdown|halt)$ ]] && can_login=0

    if (( can_login )) && [[ -z "$GLOBAL_METHOD" && -n "$(password_method "$config")" ]]; then
        PASSWORD_USERS+=("$user")
    fi

    # A home folder on an unreachable network share would block every read.
    limit 5 stat "${home%/}/.ssh/." &>/dev/null
    if timed_out "$?"; then
        warn "Could not check SSH keys for ${user}: ${home} did not respond"
        (( can_login )) && NO_KEY_LOGIN+=("$user")
        continue
    fi

    patterns="$(sshd_value authorizedkeysfile "$config")"
    [[ -n "$patterns" ]] || patterns=".ssh/authorized_keys .ssh/authorized_keys2"

    before=$KEY_COUNT
    SHELL_KEYS=0
    read -r -a pattern_list <<< "$patterns"
    for path in "${pattern_list[@]}"; do
        [[ "$path" == "none" ]] && continue
        path="${path//%h/"$home"}"
        path="${path//%u/"$user"}"
        path="${path//%U/"$uid"}"
        path="${path//%%/%}"
        [[ "$path" == /* ]] || path="${home%/}/$path"
        [[ -f "$path" && -s "$path" ]] || continue
        trusted=1
        if [[ "$(sshd_value strictmodes "$config")" == "yes" ]] \
            && ! sshd_trusts_file "$path" "$uid" "$home"; then
            trusted=0
            KEY_NOTES+=("${user}: SSH ignores ${path} because it or a folder above it has unsafe ownership or permissions")
        fi
        read_authorized_keys "$path" "$user" "$trusted"
    done
    read_private_keys "${home%/}/.ssh" "$user"

    # Who could still log in if passwords were turned off?
    if (( can_login )); then
        if (( SHELL_KEYS )) && [[ "$(sshd_value pubkeyauthentication "$config")" == "yes" ]] \
            && [[ "$user" != "root" || "$(sshd_value permitrootlogin "$config")" =~ ^(yes|without-password|prohibit-password)$ ]]; then
            KEY_USERS+=("$user")
        else
            NO_KEY_LOGIN+=("$user")
        fi
    fi

    (( can_login && KEY_COUNT == before )) && NO_KEYS+=("$user")
done <<< "$USER_LIST"

printf '\nLogin keys (who can log in to this server): %d\n' "$KEY_COUNT"
if (( ${#LOGIN_ROWS[@]} )); then
    print_table "USER${SEP}TYPE${SEP}COMMENT${SEP}LAST USED${SEP}CHANGED${SEP}FINGERPRINT" "${LOGIN_ROWS[@]}"
fi

if (( ${#PRIVATE_ROWS[@]} )); then
    printf '\nPrivate keys stored in .ssh folders: %d\n' "${#PRIVATE_ROWS[@]}"
    print_table "USER${SEP}TYPE${SEP}FILE${SEP}CHANGED${SEP}FINGERPRINT" "${PRIVATE_ROWS[@]}"
fi

printf '\n'
(( ${#NO_KEYS[@]} )) && printf 'Login users with no login keys: %s\n' "${NO_KEYS[*]}"
for note in "${KEY_NOTES[@]}"; do
    info "$note"
done
if (( JOURNAL_PARTIAL )); then
    info "The system journal is large, so reading stopped after ${JOURNAL_LIMIT} seconds. Keys showing \"none found\" may have older logins"
elif [[ -n "$LOG_START" ]]; then
    info "\"Last used\" comes from the system journal, which starts on ${LOG_START}"
else
    info "\"Last used\" is unavailable because the system journal could not be read"
fi
if (( USER_LOOKUP_STOPPED )); then
    info "There are many users, so per-user SSH settings (Match rules) were only read for the first ${USER_LOOKUP_LIMIT} seconds. Later users are shown with the default settings"
fi
info "\"Changed\" is when the key's file last changed. SSH does not record when a login key was added"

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
            warn_red "SSH password authentication is ON" ;;
        keyboard-interactive)
            warn_red "SSH still accepts passwords: PasswordAuthentication is off, but KbdInteractiveAuthentication is on" ;;
        *)
            if (( ${#PASSWORD_USERS[@]} )); then
                warn_red "SSH password authentication is OFF by default but ON for: ${PASSWORD_USERS[*]}"
            else
                ok_green "SSH password authentication is OFF"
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

f2b() { limit 10 fail2ban-client "$@"; }

# First line of a setting, or "unknown".
jail_get() {
    local value
    value="$(f2b get "$@" 2>/dev/null | head -n 1)"
    printf '%s' "${value:-unknown}"
}

# Join the "|- item" / "`- item" lines of a setting, or "none".
jail_list() {
    local value
    value="$(f2b get "$@" 2>/dev/null \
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
    status="$(f2b status "$jail" 2>/dev/null)"
    actions="$(f2b get "$jail" actions 2>/dev/null | tail -n +2 | paste -sd' ' -)"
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
        port="$(f2b get "$jail" action "$action" port 2>/dev/null)" \
            && printf '  Ports:        %s (%s)\n' "$port" "$action"
    done
    printf '  Banned:       %s now, %s total\n' \
        "$(sed -n 's/.*Currently banned:[[:space:]]*//p' <<< "$status")" \
        "$(sed -n 's/.*Total banned:[[:space:]]*//p' <<< "$status")"
    printf '  Defined in:   %s\n' "${files:-unknown}"
}

F2B_STATUS=0
if command -v fail2ban-client &>/dev/null; then
    f2b ping &>/dev/null
    F2B_STATUS=$?
fi

if ! command -v fail2ban-client &>/dev/null; then
    warn "fail2ban is NOT installed (install it with: apt install fail2ban)"
elif timed_out "$F2B_STATUS"; then
    warn "fail2ban is installed but NOT responding (check: systemctl status fail2ban)"
elif (( F2B_STATUS != 0 )); then
    warn "fail2ban is installed but NOT running (check: systemctl status fail2ban)"
else
    ok "fail2ban is installed and running"
    jails="$(f2b status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr -d ',')"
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

# --- Turn off password authentication ----------------------------------------
DROP_IN="/etc/ssh/sshd_config.d/00-disable-password-auth.conf"
MAIN_CONFIG="/etc/ssh/sshd_config"

passwords_are_off() {
    local config
    config="$(sshd -T 2>/dev/null)" && [[ -z "$(password_method "$config")" ]]
}

reload_sshd() {
    if [[ -d /run/systemd/system ]]; then
        systemctl try-reload-or-restart ssh
    else
        service ssh reload
    fi
}

turn_off_passwords() {
    local kbd="KbdInteractiveAuthentication" settings backup

    # OpenSSH before 8.7 only knows the older name.
    grep -q '^kbdinteractiveauthentication ' <<< "$SSHD_GLOBAL" || kbd="ChallengeResponseAuthentication"
    settings="$(printf '%s\n' "# Added by server-security-check.sh" \
        "PasswordAuthentication no" "${kbd} no")"

    # sshd uses the first value it reads, so a file that sorts first wins.
    if [[ -d "${DROP_IN%/*}" && ! -e "$DROP_IN" ]]; then
        printf '%s\n' "$settings" > "$DROP_IN"
        if passwords_are_off && reload_sshd; then
            printf 'Saved to %s. To undo, delete it and run: systemctl reload ssh\n' "$DROP_IN"
            return 0
        fi
        rm -f "$DROP_IN"
    fi

    # That folder is missing, unused, or overridden: use the top of the main file.
    backup="${MAIN_CONFIG}.bak-$(date +%Y%m%d%H%M%S)"
    cp -p "$MAIN_CONFIG" "$backup" || return 1
    if { printf '%s\n\n' "$settings"; cat "$backup"; } > "$MAIN_CONFIG" \
        && passwords_are_off && reload_sshd; then
        printf 'Saved to %s. The previous version is %s\n' "$MAIN_CONFIG" "$backup"
        return 0
    fi
    cat "$backup" > "$MAIN_CONFIG" && rm -f "$backup"
    reload_sshd &>/dev/null
    return 1
}

# Prints each line in a solid block, with a border so it stands out without color.
print_alert() {
    local line border
    printf -v border '%*s' 68 ''
    border="${border// /*}"
    printf '%s%s%s\n' "$ALERT" "$border" "$RESET"
    for line in "$@"; do
        printf '%s* %-64s *%s\n' "$ALERT" "$line" "$RESET"
    done
    printf '%s%s%s\n' "$ALERT" "$border" "$RESET"
}

offer_password_fix() {
    local reply methods me
    methods="$(sshd_value authenticationmethods "$SSHD_GLOBAL")"

    printf '\n'
    if [[ -n "$methods" && "$methods" != "any" ]]; then
        info "Not offering to turn off passwords: AuthenticationMethods is set (${methods}), so change it by hand"
        return
    fi
    if (( ${#KEY_USERS[@]} == 0 )); then
        print_alert "STOP: PASSWORD LOGIN CANNOT BE TURNED OFF YET" \
            "No user on this server has a working SSH key."
        printf '%sTurning it off now would lock everyone out of SSH.%s\n\n' "$RED" "$RESET"
        printf 'Add a key first. From your own computer, run:\n'
        printf '  ssh-copy-id <user>@<this-server>\n'
        printf 'Check that you can log in with it, then run this script again.\n'
        return
    fi

    printf 'SSH accepts passwords. You can turn them off here.\n\n'
    print_alert "WARNING: YOU MUST HAVE A WORKING SSH KEY BEFORE YOU DO THIS" \
        "Without one, you will be LOCKED OUT of SSH on this server."
    printf '\n'
    printf 'If you turn passwords off:\n'
    printf '  Can still log in with a key:  %s\n' "${KEY_USERS[*]}"
    printf '  Cannot log in over SSH:       %s\n' "${NO_KEY_LOGIN[*]:-none}"
    # The account this person logged in with, even when using sudo or su.
    me="${SUDO_USER:-$(logname 2>/dev/null || id -un)}"
    if [[ " ${KEY_USERS[*]} " != *" ${me} "* ]]; then
        printf '\n%s[WARN] You are logged in as %s, which has NO working SSH key.\n' "$RED" "$me"
        printf 'Continue only if you can log in as one of the users with a key.%s\n' "$RESET"
    fi
    printf '\n%sTest your key in a second window before you continue.%s\n' "$YELLOW" "$RESET"
    read -r -p 'Turn off SSH password authentication now? (y/N) ' reply || reply=""
    if [[ ! "${reply,,}" =~ ^(y|yes)$ ]]; then
        printf 'No changes made.\n'
        return
    fi

    if ! turn_off_passwords; then
        printf '[WARN] Could not turn off password authentication. The SSH settings were put back.\n' >&2
        return
    fi
    printf '%sKeep this session open and test a new SSH login before you disconnect.%s\n' "$YELLOW" "$RESET"
    printf '\nRunning the check again...\n'
    cleanup  # exec skips the exit trap
    exec bash "${BASH_SOURCE[0]}"
}

# --- Summary -----------------------------------------------------------------
section "SUMMARY: $(hostname -s 2>/dev/null || uname -n)"

if (( ${#ISSUES[@]} == 0 )); then
    ok "No warnings"
    exit 0
fi
for issue in "${ISSUES[@]}"; do
    color=""
    for red_issue in "${RED_ISSUES[@]}"; do
        [[ "$issue" == "$red_issue" ]] && color="$RED"
    done
    printf '%s[WARN] %s%s\n' "$color" "$issue" "${color:+$RESET}"
done

# Only ask when someone is there to answer, never from cron or systemd.
if [[ -n "$GLOBAL_METHOD" && -t 0 && -t 1 ]]; then
    offer_password_fix
fi
exit 1
