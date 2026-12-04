#!/bin/bash
# ============================================================
# qqMonitorTemps - live CPU temperature and frequency readout
#
# Intended to be run alongside qqStressCpu2 and qqThermalManager
# during thermal characterization. It does not control anything;
# it only reads the same hwmon temperature sensor and the same
# cpufreq scaling_cur_freq that the other two scripts use, so
# the numbers on screen match what the manager is acting on.
#
# Usage: ./qqMonitorTemps
# Stop with Ctrl+C. No root required for reading.
# ============================================================

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ---------- discover online cores ----------
CORES=()
for d in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
    [ -d "$d" ] || continue
    cpu=$(basename "$(dirname "$d")")
    CORES+=("${cpu#cpu}")
done

if [ "${#CORES[@]}" -eq 0 ]; then
    echo -e "${RED}Error: no cpufreq directories found.${NC}" >&2
    exit 1
fi

# ---------- discover a temperature sensor ----------
# Same search order as qqThermalManager and qqStressCpu2.
TEMP_PATH=""
for hw in /sys/class/hwmon/hwmon*; do
    [ -d "$hw" ] || continue
    name=$(cat "$hw/name" 2>/dev/null || echo "")
    case "$name" in
        k10temp|coretemp|zenpower|cpu_thermal|cpu-thermal|soc_thermal)
            for t in "$hw"/temp*_input; do
                [ -r "$t" ] || continue
                TEMP_PATH="$t"
                break
            done
            ;;
    esac
    [ -n "$TEMP_PATH" ] && break
done
if [ -z "$TEMP_PATH" ]; then
    for t in /sys/class/hwmon/hwmon*/temp*_input; do
        [ -r "$t" ] || continue
        TEMP_PATH="$t"
        break
    done
fi

if [ -z "$TEMP_PATH" ]; then
    echo -e "${RED}Error: no readable temperature sensor found.${NC}" >&2
    echo "Load a hwmon driver for your CPU (k10temp, coretemp, zenpower, etc.)." >&2
    exit 1
fi

cleanup() {
    echo ""
    echo "Monitor stopped."
    exit 0
}
trap cleanup INT TERM

echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}  qqMonitorTemps${NC}"
echo -e "${BLUE}========================================${NC}"
echo -e "${GREEN}Cores:      ${CORES[*]}${NC}"
echo -e "${GREEN}Temperature: ${TEMP_PATH}${NC}"
echo -e "${YELLOW}Press Ctrl+C to stop.${NC}"
echo ""
sleep 1

while true; do
    raw=$(cat "$TEMP_PATH" 2>/dev/null || echo "")
    if [ -n "$raw" ]; then
        temp=$(awk -v v="$raw" 'BEGIN { printf "%.1f", v/1000 }')
        if awk -v t="$temp" 'BEGIN { exit !(t >= 90) }'; then
            tc="$RED"
        elif awk -v t="$temp" 'BEGIN { exit !(t >= 85) }'; then
            tc="$YELLOW"
        elif awk -v t="$temp" 'BEGIN { exit !(t >= 75) }'; then
            tc="$BLUE"
        else
            tc="$GREEN"
        fi
        temp_str="${tc}Temp: ${temp}C${NC}"
    else
        temp_str="${RED}Temp: n/a${NC}"
    fi

    # Per-core frequency. Show each core so a pinned core is visible.
    freq_str=""
    for cpu in "${CORES[@]}"; do
        khz=$(cat "/sys/devices/system/cpu/cpu${cpu}/cpufreq/scaling_cur_freq" 2>/dev/null || echo 0)
        mhz=$((khz / 1000))
        freq_str="${freq_str}  cpu${cpu}: ${mhz}MHz"
    done

    load=$(awk '{print $1}' /proc/loadavg)
    load_pct=$(awk -v l="$load" -v c="${#CORES[@]}" 'BEGIN { printf "%.0f", (l/c)*100 }')

    printf '\r\033[K%s  |  Load: %s%%  |%s' "$temp_str" "$load_pct" "$freq_str"
    sleep 1
done
