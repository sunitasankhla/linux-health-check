#!/usr/bin/env bash
#
# healthcheck.sh - Linux server health check
#
# Checks CPU load, memory, disk usage, critical services, DNS resolution and
# top resource-hungry processes. Prints a report, appends it to a log file and
# exits with a status code that monitoring tools or cron can act on.
#
# Exit codes: 0 = all OK, 1 = at least one WARNING, 2 = at least one CRITICAL
#
# Usage: ./healthcheck.sh [-c config_file] [-q] [-h]

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ------------------------------------------------------------------ defaults
# Every value can be overridden in a config file or as an environment variable.
CPU_WARN="${CPU_WARN:-70}"        # % of capacity (load average / cores)
CPU_CRIT="${CPU_CRIT:-90}"
MEM_WARN="${MEM_WARN:-80}"        # % of memory in use
MEM_CRIT="${MEM_CRIT:-90}"
DISK_WARN="${DISK_WARN:-80}"      # % of filesystem used
DISK_CRIT="${DISK_CRIT:-90}"
SERVICES="${SERVICES:-sshd cron}" # space-separated; matched by systemd unit or process name
DNS_HOSTS="${DNS_HOSTS:-google.com}"
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/logs/healthcheck.log}"
LOG_MAX_LINES="${LOG_MAX_LINES:-5000}"
ALERT_EMAIL="${ALERT_EMAIL:-}"    # optional; needs the `mail` command
QUIET=0
CONFIG_FILE=""

usage() {
    cat <<USAGE
Usage: $(basename "$0") [-c config_file] [-q] [-h]
  -c FILE   load settings from FILE (see healthcheck.conf.example)
  -q        quiet: print only warnings and critical issues
  -h        show this help
Exit codes: 0 OK, 1 WARNING, 2 CRITICAL
USAGE
}

while getopts ":c:qh" opt; do
    case "$opt" in
        c) CONFIG_FILE="$OPTARG" ;;
        q) QUIET=1 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 64 ;;
    esac
done

if [[ -n "$CONFIG_FILE" ]]; then
    if [[ ! -r "$CONFIG_FILE" ]]; then
        echo "Config file not readable: $CONFIG_FILE" >&2
        exit 64
    fi
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

# ------------------------------------------------------------------- helpers
STATUS=0          # worst status seen so far
REPORT=""         # full text of this run, for the log and email

record() {        # record <level> <message>
    local level="$1" msg="$2" line
    printf -v line '[%-4s] %s' "$level" "$msg"
    REPORT+="$line"$'\n'
    if [[ "$QUIET" -eq 0 || "$level" != "OK" ]]; then
        echo "$line"
    fi
    case "$level" in
        WARN) (( STATUS < 1 )) && STATUS=1 ;;
        CRIT) (( STATUS < 2 )) && STATUS=2 ;;
    esac
}

section() {
    REPORT+=$'\n'"== $1 =="$'\n'
    [[ "$QUIET" -eq 0 ]] && printf '\n== %s ==\n' "$1"
}

# level_for <value> <warn> <crit>  -> prints OK, WARN or CRIT
level_for() {
    local value="$1" warn="$2" crit="$3"
    if   (( value >= crit )); then echo "CRIT"
    elif (( value >= warn )); then echo "WARN"
    else echo "OK"
    fi
}

have() { command -v "$1" >/dev/null 2>&1; }

# -------------------------------------------------------------------- checks
check_system_info() {
    section "System"
    local host os up
    host="$(hostname)"
    os="$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}" || uname -s)"
    up="$(uptime -p 2>/dev/null || uptime)"
    record "INFO" "Host: $host | OS: $os | Kernel: $(uname -r)"
    record "INFO" "Uptime: $up"
}

check_cpu() {
    section "CPU"
    local cores load pct
    cores="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)"
    load="$(cut -d' ' -f1 /proc/loadavg)"
    # load average relative to core count, as a whole-number percentage
    pct="$(awk -v l="$load" -v c="$cores" 'BEGIN { printf "%d", (l / c) * 100 }')"
    record "$(level_for "$pct" "$CPU_WARN" "$CPU_CRIT")" \
        "CPU load ${pct}% of capacity (load avg $(cut -d' ' -f1-3 /proc/loadavg), $cores cores)"
}

check_memory() {
    section "Memory"
    local total avail used pct swap_total swap_free
    total="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
    avail="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
    used=$(( total - avail ))
    pct=$(( used * 100 / total ))
    record "$(level_for "$pct" "$MEM_WARN" "$MEM_CRIT")" \
        "Memory ${pct}% used ($(( used / 1024 )) MB of $(( total / 1024 )) MB)"

    swap_total="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
    swap_free="$(awk '/^SwapFree:/ {print $2}' /proc/meminfo)"
    if (( swap_total > 0 )); then
        local swap_pct=$(( (swap_total - swap_free) * 100 / swap_total ))
        record "$(level_for "$swap_pct" 50 80)" "Swap ${swap_pct}% used"
    fi
}

check_disk() {
    section "Disk"
    local line pct mount found=0
    # -P gives stable POSIX output; skip pseudo filesystems
    while read -r line; do
        pct="$(awk '{gsub("%","",$5); print $5}' <<<"$line")"
        mount="$(awk '{print $6}' <<<"$line")"
        [[ "$pct" =~ ^[0-9]+$ ]] || continue
        found=1
        record "$(level_for "$pct" "$DISK_WARN" "$DISK_CRIT")" "Disk ${pct}% used on $mount"
    done < <(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | tail -n +2)
    if (( found == 0 )); then
        # container or minimal system: fall back to the root filesystem
        line="$(df -P / | tail -n 1)"
        pct="$(awk '{gsub("%","",$5); print $5}' <<<"$line")"
        record "$(level_for "$pct" "$DISK_WARN" "$DISK_CRIT")" "Disk ${pct}% used on /"
    fi

    # inode exhaustion looks like a full disk but df -P does not show it
    local ipct
    ipct="$(df -Pi / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')"
    if [[ "$ipct" =~ ^[0-9]+$ ]]; then
        record "$(level_for "$ipct" "$DISK_WARN" "$DISK_CRIT")" "Inodes ${ipct}% used on /"
    fi
}

service_running() {
    local svc="$1"
    # Prefer systemd when it is the init system, then fall back to a process-name match
    if have systemctl && [[ -d /run/systemd/system ]] && systemctl is-active --quiet "$svc" 2>/dev/null; then
        return 0
    fi
    pgrep -x "$svc" >/dev/null 2>&1
}

check_services() {
    section "Services"
    local svc
    for svc in $SERVICES; do
        if service_running "$svc"; then
            record "OK" "Service $svc is running"
        else
            record "CRIT" "Service $svc is NOT running"
        fi
    done
}

check_dns() {
    section "DNS"
    local host ok
    for host in $DNS_HOSTS; do
        ok=1
        if have dig; then
            [[ -n "$(dig +short +time=3 +tries=1 "$host" 2>/dev/null)" ]] && ok=0
        elif have nslookup; then
            nslookup -timeout=3 "$host" >/dev/null 2>&1 && ok=0
        else
            getent hosts "$host" >/dev/null 2>&1 && ok=0
        fi
        if (( ok == 0 )); then
            record "OK" "DNS resolves $host"
        else
            record "CRIT" "DNS cannot resolve $host"
        fi
    done
}

check_top_processes() {
    section "Top processes"
    local line
    REPORT+="(by CPU)"$'\n'
    [[ "$QUIET" -eq 0 ]] && echo "(by CPU)"
    while IFS= read -r line; do
        REPORT+="  $line"$'\n'
        [[ "$QUIET" -eq 0 ]] && echo "  $line"
    done < <(ps -eo pid,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -n 4)
}

# ----------------------------------------------------------------- reporting
write_log() {
    local dir
    dir="$(dirname "$LOG_FILE")"
    mkdir -p "$dir" 2>/dev/null || return 0
    {
        echo "---- $(date '+%Y-%m-%d %H:%M:%S') status=$1 ----"
        printf '%s' "$REPORT"
    } >>"$LOG_FILE" 2>/dev/null || return 0
    # keep the log from growing forever
    if [[ -f "$LOG_FILE" ]] && (( $(wc -l <"$LOG_FILE") > LOG_MAX_LINES )); then
        tail -n "$LOG_MAX_LINES" "$LOG_FILE" >"$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
}

send_alert() {
    [[ -n "$ALERT_EMAIL" ]] || return 0
    if ! have mail; then
        echo "ALERT_EMAIL set but the 'mail' command is not installed" >&2
        return 0
    fi
    printf '%s' "$REPORT" | mail -s "[$1] Health check on $(hostname)" "$ALERT_EMAIL"
}

main() {
    check_system_info
    check_cpu
    check_memory
    check_disk
    check_services
    check_dns
    check_top_processes

    local label
    case "$STATUS" in
        0) label="OK" ;;
        1) label="WARNING" ;;
        *) label="CRITICAL" ;;
    esac
    section "Summary"
    echo "Overall status: $label"
    REPORT+="Overall status: $label"$'\n'

    write_log "$label"
    (( STATUS > 0 )) && send_alert "$label"
    exit "$STATUS"
}

main
