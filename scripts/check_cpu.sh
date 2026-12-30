#!/usr/bin/env bash
# check_cpu.sh - Watch CPU load and investigate spikes
#
# Usage: ./check_cpu.sh [--sample] [threshold] [interval]
#   --sample   Enable call-stack sampling of the top process on spikes
#   threshold  1-min load avg that triggers investigation (default: 75% of CPU count)
#   interval   Seconds between checks (default: 5)
#
# Env overrides:
#   CPU_LOG_DIR      Where to write spike logs (default: /tmp/cpu_watch)
#   CPU_SAMPLE_SECS  How long to sample the top process with `sample` (default: 5)
#   CPU_TOP_N        Number of top processes to show (default: 5)
#   CPU_COOLDOWN     Seconds before re-alerting on the same spike (default: 60)

DO_SAMPLE=false
while [[ $1 == --* ]]; do
    case $1 in
        --sample) DO_SAMPLE=true; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

NCPU=$(sysctl -n hw.logicalcpu)
THRESHOLD=${1:-$(awk "BEGIN { printf \"%.2f\", $NCPU * 0.75 }")}
INTERVAL=${2:-5}
LOG_DIR=${CPU_LOG_DIR:-/tmp/cpu_watch}
SAMPLE_SECS=${CPU_SAMPLE_SECS:-5}
TOP_N=${CPU_TOP_N:-5}
COOLDOWN=${CPU_COOLDOWN:-60}

mkdir -p "$LOG_DIR"

# Colors
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; RESET='\033[0m'

printf "CPU Watch  cpus=%s  threshold=%s  interval=%ss  sample=%s\n" \
    "$NCPU" "$THRESHOLD" "$INTERVAL" "$DO_SAMPLE"
echo "Logs: $LOG_DIR  |  Ctrl+C to stop"
echo ""

# Get 1-minute load average
get_load() {
    sysctl -n vm.loadavg | awk '{print $2}'
}

# Returns 0 (true) if load > threshold
is_high_load() {
    awk "BEGIN { exit ($1 > $THRESHOLD) ? 0 : 1 }"
}

investigate() {
    local load=$1
    local ts
    ts=$(date '+%Y-%m-%d_%H-%M-%S')
    local logfile="$LOG_DIR/spike_${ts}.log"

    printf "${RED}>>> SPIKE %s${RESET} (threshold %s) — %s\n" \
        "$load" "$THRESHOLD" "$logfile"

    {
        echo "== Spike $(date '+%H:%M:%S')  load=$load  threshold=$THRESHOLD  cpus=$NCPU =="

        ps -Ao pid,pcpu,pmem,comm -r \
            | head -$(( TOP_N + 1 )) \
            | awk '
                NR==1 { printf "  %-7s %6s %6s  %s\n", $1, $2, $3, $4 }
                NR>1  { printf "  %-7s %5s%% %5s%%  %s\n", $1, $2, $3, $4 }
            '

        # Identify the top CPU process (PID 0 = kernel, skip it)
        local top_pid top_name
        top_pid=$(ps -Ao pid,pcpu -r \
            | awk 'NR>1 && $1 != 0 {print $1; exit}')
        top_name=$(ps -p "$top_pid" -o comm= 2>/dev/null | xargs basename 2>/dev/null)

        printf "  Top: PID %s (%s)\n" "$top_pid" "$top_name"

        if $DO_SAMPLE; then
            echo "  -- sample ${SAMPLE_SECS}s --"
            if ! sample "$top_pid" "$SAMPLE_SECS" -file /dev/stdout 2>/dev/null; then
                echo "  (sample failed — process may have exited, or try: sudo $0)"
            fi
        fi

    } | tee "$logfile"
    echo ""
}

# --- Main loop ---
last_alert=0

while true; do
    load=$(get_load)
    now=$(date +%s)

    if is_high_load "$load"; then
        color=$RED
    else
        color=$GREEN
    fi

    printf "${color}[%s] Load: %-6s${RESET}  (threshold: %s, CPUs: %s)\n" \
        "$(date '+%H:%M:%S')" "$load" "$THRESHOLD" "$NCPU"

    if is_high_load "$load"; then
        elapsed=$(( now - last_alert ))
        if (( elapsed > COOLDOWN )); then
            investigate "$load"
            last_alert=$now
        else
            remaining=$(( COOLDOWN - elapsed ))
            printf "${YELLOW}    (cooldown: next investigation in %ds)${RESET}\n" "$remaining"
        fi
    fi

    sleep "$INTERVAL"
done
