#!/usr/bin/env bash
###############################################################################
# server-firewall-check.sh
# Prints a report covering:
#   - which firewall tools are in use: nftables, ufw, firewalld, Proxmox
#   - whether incoming connections are blocked by default, for IPv4 and IPv6
#   - the active chains and incoming rules
#   - whether the rules come back after a restart
#
# PREREQUISITES: nftables (nft). Run as root.
# USAGE:         server-firewall-check.sh
# EXIT STATUS:   0 = no warnings, 1 = warnings found, 2 = could not run
#
# Read-only. It never changes firewall rules.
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

MAX_RULES=60

enabled_at_boot() {
    if systemctl -q is-enabled "$1" 2>/dev/null; then printf 'yes'; else printf 'no'; fi
}

# --- Firewall tools ----------------------------------------------------------
section "FIREWALL TOOLS"
UFW=0 FIREWALLD=0 PVE=0 NFT_SERVICE=0 PERSISTENT=0
declare -a TOOLS=()

if command -v ufw &>/dev/null; then
    ufw_status="$(limit 10 ufw status verbose 2>/dev/null)"
    grep -q '^Status: active' <<< "$ufw_status" && UFW=1
    # ufw starts at boot only if its own setting is on as well as its service.
    boot="$(enabled_at_boot ufw.service)"
    grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null || boot="no"
    TOOLS+=("ufw${SEP}$( (( UFW )) && echo on || echo off )${SEP}${boot}")
fi
if command -v firewall-cmd &>/dev/null; then
    [[ "$(limit 10 firewall-cmd --state 2>/dev/null)" == "running" ]] && FIREWALLD=1
    TOOLS+=("firewalld${SEP}$( (( FIREWALLD )) && echo on || echo off )${SEP}$(enabled_at_boot firewalld.service)")
fi
if command -v pve-firewall &>/dev/null; then
    limit 10 pve-firewall status 2>/dev/null | grep -q 'enabled/running' && PVE=1
    TOOLS+=("Proxmox firewall${SEP}$( (( PVE )) && echo on || echo off )${SEP}$(enabled_at_boot pve-firewall.service)")
fi
if [[ -f /etc/nftables.conf ]] || command -v nft &>/dev/null; then
    [[ "$(enabled_at_boot nftables.service)" == "yes" ]] && NFT_SERVICE=1
    TOOLS+=("nftables service${SEP}$(systemctl is-active nftables.service 2>/dev/null | grep -qx active && echo on || echo off)${SEP}$( (( NFT_SERVICE )) && echo yes || echo no )")
fi
if [[ "$(enabled_at_boot netfilter-persistent.service)" == "yes" ]]; then
    PERSISTENT=1
    TOOLS+=("netfilter-persistent${SEP}on${SEP}yes")
fi

if (( ${#TOOLS[@]} )); then
    print_table "TOOL${SEP}STATUS${SEP}STARTS AT BOOT" "${TOOLS[@]}"
else
    info "No firewall tools are installed"
fi

if (( UFW + FIREWALLD + PVE > 1 )); then
    warn "More than one firewall tool is on. They can override each other, so use only one"
fi
if (( NFT_SERVICE && UFW + FIREWALLD > 0 )) && grep -qs '^[[:space:]]*flush ruleset' /etc/nftables.conf; then
    warn "The nftables service also starts at boot and clears all rules first, which can wipe the rules of ufw or firewalld"
fi

# --- Active rules ------------------------------------------------------------
# Reads `nft list ruleset` and prints one line per result:
#   CHAIN family table chain hook policy rule-count
#   RULE  chain rule           (rules in chains that handle incoming traffic)
#   BLOCK 4|6                  (incoming traffic is blocked by default)
#   NAT                        (ports are forwarded, as Docker does)
# The default is worked out by following rules with no conditions, because some
# firewalls use "policy accept" and end with a drop rule instead.
analyze_ruleset() {
    awk -v sep="$SEP" '
        function verdict(table, chain, depth,    n, list, i, rule, parts, result) {
            if (depth > 20) return ""
            n = split(rules[table, chain], list, "\n")
            for (i = 1; i <= n; i++) {
                rule = list[i]
                sub(/ ?comment ".*"$/, "", rule)
                # Counting and logging do not decide anything, so skip past them.
                do {
                    before = rule
                    sub(/^counter( packets [0-9]+ bytes [0-9]+)? ?/, "", rule)
                    if (sub(/^log ?/, "", rule))
                        while (sub(/^(prefix "[^"]*"|level [a-z]+|group [0-9]+|snaplen [0-9]+|queue-threshold [0-9]+|flags (all|tcp sequence,options|tcp sequence|tcp options|ip options|skuid|ether)) ?/, "", rule));
                } while (rule != before)
                if (rule == "drop" || rule ~ /^reject( |$)/) return "drop"
                if (rule == "accept") return "accept"
                if (rule == "return") return ""
                if (rule ~ /^(jump|goto) [^ ]+$/) {
                    split(rule, parts, " ")
                    result = verdict(table, parts[2], depth + 1)
                    if (result != "") return result
                    if (parts[1] == "goto") return ""
                }
            }
            return ""
        }
        /^table / { table = $2 " " $3; next }
        /^\tchain / { chain = $2; order[++count] = table SUBSEP chain; next }
        /^\t}/ { chain = ""; next }
        chain != "" && /^\t\ttype / {
            for (i = 1; i < NF; i++) {
                if ($i == "type") type[table, chain] = $(i + 1)
                if ($i == "hook") hook[table, chain] = $(i + 1)
                if ($i == "policy") { p = $(i + 1); sub(/;/, "", p); policy[table, chain] = p }
            }
            next
        }
        chain != "" && /^\t\t[^\t}]/ {
            rule = substr($0, 3)
            if (rule ~ /^#/) next
            rules[table, chain] = rules[table, chain] (total[table, chain]++ ? "\n" : "") rule
            if (rule ~ /dnat/) nat = 1
        }
        END {
            for (c = 1; c <= count; c++) {
                split(order[c], id, SUBSEP)
                t = id[1]; name = id[2]
                if (!((t, name) in hook)) continue
                split(t, fam, " ")
                print "CHAIN" sep fam[1] sep fam[2] sep name sep hook[t, name] sep (policy[t, name] == "" ? "accept" : policy[t, name]) sep total[t, name] + 0
                if (hook[t, name] != "input" || type[t, name] != "filter") continue
                # Bridge, ARP, and netdev tables do not filter connections to the server.
                if (fam[1] != "ip" && fam[1] != "ip6" && fam[1] != "inet") continue
                n = split(rules[t, name], list, "\n")
                for (i = 1; i <= n; i++) print "RULE" sep fam[1] " " fam[2] " " name sep list[i]
                result = verdict(t, name, 0)
                if (result == "") result = policy[t, name]
                if (result == "drop") {
                    if (fam[1] != "ip6") print "BLOCK" sep 4
                    if (fam[1] != "ip") print "BLOCK" sep 6
                }
            }
            if (nat) print "NAT"
        }'
}

READABLE=1
analysis=""
if command -v nft &>/dev/null; then
    if ruleset="$(limit 20 nft list ruleset 2>/dev/null)"; then
        analysis="$(analyze_ruleset <<< "$ruleset")"
    else
        READABLE=0
    fi
else
    READABLE=0
fi

# Rules from the older iptables system, which nft cannot show.
legacy_blocks() {
    local rules
    [[ -s "/proc/net/$2" ]] || return 1
    rules="$(limit 10 "$1" -t filter 2>/dev/null)" || return 1
    grep -qE '^(:INPUT DROP|-A INPUT -j (DROP|REJECT))' <<< "$rules"
}

BLOCK4=0 BLOCK6=0
grep -qx "BLOCK${SEP}4" <<< "$analysis" && BLOCK4=1
grep -qx "BLOCK${SEP}6" <<< "$analysis" && BLOCK6=1
legacy_blocks iptables-legacy-save ip_tables_names && BLOCK4=1
legacy_blocks ip6tables-legacy-save ip6_tables_names && BLOCK6=1

section "INCOMING CONNECTIONS"
if (( ! READABLE && ! BLOCK4 && ! UFW && ! FIREWALLD && ! PVE )); then
    if command -v nft &>/dev/null; then
        warn "Could not read the firewall rules with nft"
    else
        warn "Could not read the firewall rules: nft is not installed (apt install nftables)"
    fi
elif (( ! READABLE || PVE )); then
    # Proxmox allows or blocks by its own datacenter and node settings.
    (( BLOCK4 )) && ok "IPv4: blocked unless a rule allows it"
    (( BLOCK6 )) && ok "IPv6: blocked unless a rule allows it"
    (( BLOCK4 && BLOCK6 )) || info "A firewall tool is on, but its default could not be confirmed. Check its own settings"
else
    if (( BLOCK4 )); then
        ok "IPv4: blocked unless a rule allows it"
    else
        warn "IPv4: all incoming connections are allowed by default"
    fi
    if (( BLOCK6 )); then
        ok "IPv6: blocked unless a rule allows it"
    elif [[ -n "$(limit 5 ip -6 -o addr show scope global 2>/dev/null)" ]]; then
        warn "IPv6: all incoming connections are allowed by default"
    else
        info "IPv6: not blocked, but this server has no IPv6 network address"
    fi
fi
(( BLOCK4 )) || info "Some hosting providers filter traffic before it reaches the server, which this cannot see"

if grep -qx 'NAT' <<< "$analysis"; then
    if (( UFW )); then
        warn "Forwarded ports, such as ones published by Docker, bypass ufw rules"
    else
        info "Some ports are forwarded, as Docker does. Incoming rules do not apply to them"
    fi
fi

section "ACTIVE NFTABLES CHAINS"
mapfile -t CHAINS < <(sed -n "s/^CHAIN${SEP}//p" <<< "$analysis")
if (( ${#CHAINS[@]} )); then
    print_table "FAMILY${SEP}TABLE${SEP}CHAIN${SEP}HANDLES${SEP}DEFAULT${SEP}RULES" "${CHAINS[@]}"
else
    info "None"
fi

section "INCOMING RULES"
if (( UFW )); then
    printf '%s\n' "$ufw_status"
elif (( FIREWALLD )); then
    limit 10 firewall-cmd --list-all 2>/dev/null
elif (( PVE )); then
    info "See the Proxmox web interface, under Datacenter and each node: Firewall"
else
    mapfile -t RULES < <(sed -n "s/^RULE${SEP}//p" <<< "$analysis")
    if (( ${#RULES[@]} )); then
        previous=""
        for row in "${RULES[@]:0:MAX_RULES}"; do
            [[ "${row%%"$SEP"*}" != "$previous" ]] && printf '%s:\n' "${row%%"$SEP"*}"
            previous="${row%%"$SEP"*}"
            printf '  %s\n' "${row#*"$SEP"}"
        done
        (( ${#RULES[@]} > MAX_RULES )) && printf '... and %d more. See them all with: nft list ruleset\n' "$(( ${#RULES[@]} - MAX_RULES ))"
    else
        info "None"
    fi
fi

# --- After a restart ---------------------------------------------------------
if (( BLOCK4 || BLOCK6 || UFW || FIREWALLD || PVE )); then
    section "AFTER A RESTART"
    if [[ ! -d /run/systemd/system ]]; then
        info "Could not check, because this system does not use systemd"
    elif (( NFT_SERVICE || PERSISTENT )) \
        || printf '%s\n' "${TOOLS[@]}" | grep -q "${SEP}on${SEP}yes$"; then
        ok "The firewall starts at boot"
    else
        warn "The firewall is on now but is not set to start at boot"
    fi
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
