#!/usr/bin/env bash
###############################################################################
# server-update-check.sh
# Prints a report covering:
#   - pending package updates, security updates first
#   - whether a restart is needed
#   - whether automatic security updates are on
#   - whether the operating system version is still supported
#
# PREREQUISITES: Ubuntu, Debian, or Proxmox (apt). Run as root.
# USAGE:         server-update-check.sh
# EXIT STATUS:   0 = no warnings, 1 = warnings found, 2 = could not run
#
# It refreshes the package lists. It installs nothing unless it is run in a
# terminal and you answer yes.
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

if ! command -v apt-get &>/dev/null; then
    printf 'Error: apt-get not found. This script supports Ubuntu, Debian, and Proxmox.\n' >&2
    exit 2
fi

IS_PROXMOX=0
command -v pveversion &>/dev/null && IS_PROXMOX=1

# --- Pending updates ---------------------------------------------------------
section "PENDING UPDATES"
MAX_ROWS=30

[[ -t 1 ]] && printf '... Refreshing package lists (up to 2 minutes)\n'
if ! refresh="$(limit 120 apt-get -q -o DPkg::Lock::Timeout=30 update 2>&1)" \
    || grep -qE '^(W: Failed|E:|Err:)' <<< "$refresh"; then
    warn "Could not refresh all package lists, so this report may be out of date"
    grep -E '^(W|E):' <<< "$refresh" | head -n 3 | sed 's/^/       /'
    (( IS_PROXMOX )) && info "On Proxmox without a subscription, turn off the enterprise repositories and use no-subscription"
fi

# dist-upgrade also covers updates that need new packages, such as kernels, and
# is the upgrade method Proxmox requires. -s only simulates it.
if ! plan="$(apt-get -s dist-upgrade 2>&1)"; then
    warn "apt could not work out the updates. Try: apt-get -f install"
    plan=""
fi

# Reads `apt-cache policy` output and prints each package that has a version
# newer than the installed one in a security archive. apt names only the
# newest version, so a security fix that a later update replaced would
# otherwise not be counted. Versions are listed newest first, and "***" marks
# the installed one.
security_packages() {
    awk '
        /^[^ ]/ { name = $1; sub(/:$/, "", name); newer = 1; next }
        /^ \*\*\* / { newer = 0; next }
        newer && /^ +-?[0-9]+ +[^ ]+:\/\// && /[Ss]ecurity/ && !(name in seen) { seen[name] = 1; print name }'
}

mapfile -t pending < <(awk '/^Inst / { print $2 }' <<< "$plan")
security_names=""
if (( ${#pending[@]} )); then
    security_names="$(limit 30 apt-cache policy "${pending[@]}" 2>/dev/null | security_packages | paste -sd' ' -)"
fi

# Output: security flag, package, installed version, new version
mapfile -t UPDATES < <(awk -v sep="$SEP" -v names="$security_names" '
    BEGIN { n = split(names, list, " "); for (i = 1; i <= n; i++) known[list[i]] = 1 }
    /^Inst / {
        old = "(new)"
        if ($3 ~ /^\[/) { old = $3; gsub(/[][]/, "", old) }
        source = substr($0, index($0, "(") + 1)
        split(source, part, " ")
        security = (source ~ /[Ss]ecurity/ || $2 in known) ? "yes" : "no"
        print security sep $2 sep old sep part[1]
    }' <<< "$plan" | sort -t "$SEP" -k1,1r -k2,2)
SECURITY_COUNT="$(printf '%s\n' "${UPDATES[@]}" | grep -c '^yes')"
REMOVE_COUNT="$(grep -c '^Remv ' <<< "$plan")"

if (( ${#UPDATES[@]} == 0 )); then
    [[ -n "$plan" ]] && ok "All packages are up to date"
else
    if (( SECURITY_COUNT )); then
        warn "${SECURITY_COUNT} security update(s) are waiting to be installed"
    else
        info "No security updates are waiting"
    fi
    info "${#UPDATES[@]} package(s) to install or update in total"
    print_table "SECURITY${SEP}PACKAGE${SEP}INSTALLED${SEP}AVAILABLE" "${UPDATES[@]:0:MAX_ROWS}"
    (( ${#UPDATES[@]} > MAX_ROWS )) && printf '... and %d more\n' "$(( ${#UPDATES[@]} - MAX_ROWS ))"
    (( REMOVE_COUNT )) && info "Installing these would also remove ${REMOVE_COUNT} package(s)"
fi

held="$(apt-mark showhold 2>/dev/null | paste -sd' ' -)"
[[ -n "$held" ]] && info "Held back on purpose: ${held}"

# --- Restart -----------------------------------------------------------------
section "RESTART"
running="$(uname -r)"
newest=""
# Containers use the host's kernel, so only compare kernels elsewhere.
if ! systemd-detect-virt -cq 2>/dev/null; then
    # Compare with the same kind of kernel, such as "generic" or "pve".
    flavor="${running##*[0-9]-}"
    newest="$(find /boot -maxdepth 1 -name "vmlinuz-*-${flavor}" -printf '%f\n' 2>/dev/null \
        | sed 's/^vmlinuz-//' | sort -V | tail -n 1)"
fi

if [[ -f /run/reboot-required ]]; then
    packages="$(sort -u /run/reboot-required.pkgs 2>/dev/null | paste -sd' ' -)"
    warn "A restart is needed to finish installing updates${packages:+ (${packages})}"
elif [[ -n "$newest" && "$newest" != "$running" ]]; then
    warn "A restart is needed to use the newest kernel (running ${running}, installed ${newest})"
else
    ok "No restart needed"
fi
info "Up since $(uptime -s 2>/dev/null || echo unknown)"

# --- Automatic security updates ----------------------------------------------
section "AUTOMATIC SECURITY UPDATES"
periodic="$(apt-config dump 2>/dev/null | sed -n 's/^APT::Periodic::Unattended-Upgrade "\(.*\)";$/\1/p' | tail -n 1)"
if [[ "$(dpkg-query -W -f='${db:Status-Status}' unattended-upgrades 2>/dev/null)" == "installed" \
    && -n "$periodic" && "$periodic" != "0" ]]; then
    if [[ -d /run/systemd/system ]] && ! systemctl -q is-enabled apt-daily-upgrade.timer 2>/dev/null; then
        warn "Automatic updates are configured, but their timer (apt-daily-upgrade.timer) is off"
    else
        ok "Automatic security updates are ON"
    fi
elif (( IS_PROXMOX )); then
    info "Automatic updates are OFF, which is normal on a Proxmox host. Update it by hand"
else
    warn "Automatic security updates are OFF (package: unattended-upgrades)"
fi

# --- Operating system support ------------------------------------------------
section "OPERATING SYSTEM"
os_value() { sed -n "s/^$1=//p" /etc/os-release | tr -d '"'; }
os_id="$(os_value ID)"
codename="$(os_value VERSION_CODENAME)"
info "$(os_value PRETTY_NAME)"
(( IS_PROXMOX )) && info "$(pveversion 2>/dev/null)"

# Date in column $1 of the distro-info-data file for this release.
support_date() {
    awk -F, -v col="$1" -v name="$codename" '
        NR == 1 { for (i = 1; i <= NF; i++) if ($i == col) c = i; next }
        $3 == name && c { print $c; exit }' "/usr/share/distro-info/${os_id}.csv" 2>/dev/null
}
eol="$(support_date eol)"
today="$(date +%F)"
if [[ -z "$eol" ]]; then
    info "Support end date unknown. To check it, run: apt install distro-info-data"
elif [[ "$eol" < "$today" ]]; then
    warn "Standard support for this version ended on ${eol}. Plan an upgrade to a newer release"
elif [[ "$eol" < "$(date -d '+180 days' +%F)" ]]; then
    warn "Standard support for this version ends soon, on ${eol}"
else
    ok "Supported until ${eol}"
fi

# --- Summary -----------------------------------------------------------------
section "SUMMARY: $(hostname -s 2>/dev/null || uname -n)"

if (( ${#ISSUES[@]} == 0 )); then
    ok "No warnings"
fi
for issue in "${ISSUES[@]}"; do
    printf '[WARN] %s\n' "$issue"
done

# Only ask when someone is there to answer, never from cron or systemd.
if (( ${#UPDATES[@]} )) && [[ -t 0 && -t 1 ]]; then
    printf '\nServices may restart while updates install. Have a backup or snapshot of important servers.\n'
    read -r -p "Install ${#UPDATES[@]} update(s) now? (y/N) " reply || reply=""
    if [[ "${reply,,}" =~ ^(y|yes)$ ]]; then
        # No -y: apt shows exactly what will change and asks once more.
        if apt-get -o DPkg::Lock::Timeout=60 dist-upgrade; then
            printf '\nRunning the check again...\n'
            exec bash "${BASH_SOURCE[0]}"
        fi
        printf '[WARN] The updates were not completed.\n' >&2
    else
        printf 'No updates installed.\n'
    fi
fi

(( ${#ISSUES[@]} == 0 ))
