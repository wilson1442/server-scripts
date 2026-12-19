#!/usr/bin/env bash
###############################################################################
# server-exposure-check.sh
# Lists the network ports this server listens on, which program is behind each,
# and which ones other machines could reach. Warns about services that should
# rarely be open to a network, such as databases.
#
# PREREQUISITES: iproute2 (ss, ip). Run as root.
# USAGE:         server-exposure-check.sh
# EXIT STATUS:   0 = no warnings, 1 = warnings found, 2 = could not run
#
# Read-only. It does not look at firewall rules: use server-firewall-check.sh.
###############################################################################

# No `set -e`: one failed probe must not stop the rest of the report.
set -uo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C

if (( EUID != 0 )); then
    printf 'Error: run as root.\n' >&2
    exit 2
fi

declare -a ISSUES=()

section() { printf '\n=== %s ===\n' "$1"; }
ok()      { printf '[ OK ] %s\n' "$1"; }
info()    { printf '[INFO] %s\n' "$1"; }
warn()    { printf '[WARN] %s\n' "$1"; ISSUES+=("$1"); }

# Runs a command with a time limit in seconds, so it cannot hang the report.
limit() { timeout --foreground -k 2 "$@"; }

# print_table HEADER_ROW ROW... Fields are separated by SEP.
SEP=$'\037'
print_table() {
    local -a widths=() cells=()
    local row i line rule="" cell first=1
    for row in "$@"; do
        IFS="$SEP" read -r -a cells <<< "$row"
        for i in "${!cells[@]}"; do
            (( ${#cells[i]} > ${widths[i]:-0} )) && widths[i]=${#cells[i]}
        done
    done
    for i in "${widths[@]}"; do
        printf -v line '%*s' "$(( i + 2 ))" ''
        rule+="+${line// /-}"
    done
    rule+="+"
    printf '%s\n' "$rule"
    for row in "$@"; do
        IFS="$SEP" read -r -a cells <<< "$row"
        line=""
        for i in "${!widths[@]}"; do
            printf -v cell '| %-*s ' "${widths[i]}" "${cells[i]:-}"
            line+="$cell"
        done
        printf '%s|\n' "$line"
        (( first )) && printf '%s\n' "$rule"
        first=0
    done
    printf '%s\n' "$rule"
}

if ! command -v ss &>/dev/null; then
    printf 'Error: ss not found. Install it with: apt install iproute2\n' >&2
    exit 2
fi
if ! sockets="$(limit 20 ss -H -tulnp 2>/dev/null)"; then
    printf 'Error: could not list open ports with ss.\n' >&2
    exit 2
fi

# Container names for ports published by Docker.
containers=""
if command -v docker &>/dev/null; then
    containers="$(limit 10 docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null)"
fi

# Why a service should not normally be open to a network, or nothing.
risk_of() {
    case "$1" in
        mysqld|mariadbd|postgres|mongod|redis-server|valkey-server|memcached|beam.smp)
            printf 'database or cache'; return ;;
    esac
    case "$2" in
        3306/tcp|5432/tcp|1433/tcp|27017/tcp|6379/tcp|9200/tcp|5984/tcp|11211/*) printf 'database or cache' ;;
        2375/tcp)           printf 'Docker control without encryption' ;;
        2379/tcp)           printf 'etcd, holds cluster secrets' ;;
        23/tcp)             printf 'Telnet, unencrypted login' ;;
        21/tcp)             printf 'FTP, often unencrypted' ;;
        111/*|2049/*)       printf 'NFS file sharing' ;;
        139/tcp|445/tcp)    printf 'Windows file sharing' ;;
        3389/tcp|590[0-9]/tcp) printf 'remote desktop' ;;
    esac
}

# --- Collect -----------------------------------------------------------------
# One entry per port and program, merging IPv4 and IPv6. SCOPE is the widest
# reach seen: 0 = this server only, 1 = one address, 2 = every address.
declare -A SCOPE=() WHERE=() DOCKER_SEEN=()

# add_port KEY ADDRESS, where KEY is "port/protocol", SEP, and the program.
add_port() {
    local key="$1" addr="$2" scope where
    if [[ "$addr" == 127.* || "$addr" == "::1" || "$addr" == ::ffff:127.* ]]; then
        scope=0; where="this server only"
    elif [[ "$addr" == "*" || "$addr" == "::" || "$addr" =~ ^(0\.){3}0$ ]]; then
        scope=2; where="all addresses"
    else
        scope=1; where="$addr"
    fi
    if [[ -z "${SCOPE["$key"]:-}" ]] || (( scope > SCOPE["$key"] )); then
        SCOPE["$key"]=$scope
        WHERE["$key"]="$where"
    elif (( scope == 1 && SCOPE["$key"] == 1 )) && [[ ", ${WHERE["$key"]}, " != *", ${where}, "* ]]; then
        WHERE["$key"]+=", ${where}"
    fi
}

while read -r proto _ _ _ local_addr _ process; do
    [[ -n "$local_addr" ]] || continue
    port="${local_addr##*:}"
    addr="${local_addr%:*}"
    addr="${addr%\%*}"
    addr="${addr//[\[\]]/}"

    program="-"
    [[ "${process:-}" =~ \(\(\"([^\"]+)\" ]] && program="${BASH_REMATCH[1]//[^[:print:]]/?}"
    if [[ "$program" == "docker-proxy" ]]; then
        name="$(grep -E ":${port}->[0-9]+/${proto}" <<< "$containers" | head -n 1 | cut -d' ' -f1)"
        program="docker: ${name:-unknown container}"
        DOCKER_SEEN["${port}/${proto}"]=1
    fi

    add_port "${port}/${proto}${SEP}${program}" "$addr"
done <<< "$sockets"

# Docker can publish a port with firewall rules alone, leaving no listening
# program for ss to show. Add any published port that is not listed yet.
while read -r name published; do
    for mapping in ${published//,/ }; do
        [[ "$mapping" =~ ^(.*):([0-9]+)(-[0-9]+)?-\>[0-9-]+/([a-z]+)$ ]] || continue
        # Already listed through its listening program.
        [[ -n "${DOCKER_SEEN["${BASH_REMATCH[2]}/${BASH_REMATCH[4]}"]:-}" ]] && continue
        addr="${BASH_REMATCH[1]//[\[\]]/}"
        add_port "${BASH_REMATCH[2]}${BASH_REMATCH[3]}/${BASH_REMATCH[4]}${SEP}docker: ${name}" "$addr"
    done
done <<< "$containers"

declare -a OPEN_ROWS=() LOCAL_ROWS=() RISKY=()
while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    port="${key%%"$SEP"*}"
    program="${key#*"$SEP"}"
    if (( SCOPE["$key"] == 0 )); then
        LOCAL_ROWS+=("$key")
        continue
    fi
    risk="$(risk_of "$program" "$port")"
    OPEN_ROWS+=("${key}${SEP}${WHERE["$key"]}${SEP}${risk}")
    [[ -n "$risk" ]] && RISKY+=("Port ${port} (${program}) is open to the network: ${risk}")
done < <(printf '%s\n' "${!SCOPE[@]}" | sort -t/ -k1,1n -k2)

# --- Report ------------------------------------------------------------------
section "PORTS OPEN TO THE NETWORK"
if (( ${#OPEN_ROWS[@]} == 0 )); then
    ok "No ports are open to other machines"
else
    print_table "PORT${SEP}PROGRAM${SEP}LISTENS ON${SEP}CONCERN" "${OPEN_ROWS[@]}"
    for risk in "${RISKY[@]}"; do warn "$risk"; done
    (( ${#RISKY[@]} )) && info "If only this server uses it, set the program to listen on localhost"
    info "A firewall may still block these ports. Check with server-firewall-check"
fi

section "PORTS OPEN TO THIS SERVER ONLY"
if (( ${#LOCAL_ROWS[@]} == 0 )); then
    info "None"
else
    print_table "PORT${SEP}PROGRAM" "${LOCAL_ROWS[@]}"
fi

section "INTERNET ADDRESSES"
# Interfaces with an address that is not from a private range.
public="$(limit 5 ip -o addr show scope global 2>/dev/null | awk '
    $3 == "inet"  && $4 !~ /^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|169\.254\.)/ { print $2 " (IPv4)" }
    $3 == "inet6" && $4 ~ /^[23]/ { print $2 " (IPv6)" }' | sort -u | paste -sd, - | sed 's/,/, /g')"
if [[ -n "$public" ]]; then
    info "This server has a public address on: ${public}"
    (( ${#OPEN_ROWS[@]} )) && info "The internet can reach the open ports above unless a firewall blocks them"
else
    info "This server has only private addresses. Your router may still forward ports to it"
fi

# --- Summary -----------------------------------------------------------------
section "SUMMARY: $(hostname -s 2>/dev/null || uname -n)"

if (( ${#ISSUES[@]} == 0 )); then
    ok "No warnings"
fi
for issue in "${ISSUES[@]}"; do
    printf '[WARN] %s\n' "$issue"
done

(( ${#ISSUES[@]} == 0 ))
