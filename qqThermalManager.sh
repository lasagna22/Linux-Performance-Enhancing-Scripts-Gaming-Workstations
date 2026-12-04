#!/bin/bash
# ============================================================
# qqThermalManager - adaptive thermal frequency manager
#
# Learns which CPU frequencies are thermally safe by scoring
# each one against measured temperature over time, then holds
# the CPU at the highest frequency that has proven stable.
# Designed to prevent overheating on machines with weak or
# failing cooling by capping frequency before the temperature
# reaches the danger zone.
#
# Usage: sudo ./qqThermalManager
#
# Requirements:
#   - cpufreq sysfs at /sys/devices/system/cpu/cpu*/cpufreq/
#   - a readable temperature sensor under /sys/class/hwmon/
#   - root (writes to scaling_min_freq/scaling_max_freq)
#
# The script auto-detects:
#   - all online CPU cores
#   - the available frequency ladder for cpu0
#   - a CPU temperature sensor (k10temp, coretemp, zenpower, etc.)
#   - a usable governor (userspace preferred)
#
# If any of these cannot be found, it exits with an explanation
# instead of guessing. It never writes a frequency the hardware
# did not advertise.
# ============================================================

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m'

# Temperature thresholds (degrees Celsius)
TEMP_MAX_SAFE=75
TEMP_DANGER=85
TEMP_CRITICAL=90
SCAN_INTERVAL=3

# ---------- root check ----------
if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}Error: qqThermalManager must be run with sudo.${NC}" >&2
    exit 1
fi

# ---------- discover online cores ----------
CORES=()
for d in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
    [ -d "$d" ] || continue
    cpu=$(basename "$(dirname "$d")")
    CORES+=("${cpu#cpu}")
done

if [ "${#CORES[@]}" -eq 0 ]; then
    echo -e "${RED}Error: no cpufreq directories found.${NC}" >&2
    echo "This system does not expose CPU frequency scaling to userspace." >&2
    echo "Check that the cpufreq driver is loaded (e.g. amd_pstate, acpi-cpufreq)." >&2
    exit 1
fi

# ---------- discover frequency ladder from cpu0 ----------
FREQ_FILE="/sys/devices/system/cpu/cpu${CORES[0]}/cpufreq/scaling_available_frequencies"
if [ ! -r "$FREQ_FILE" ]; then
    echo -e "${RED}Error: cannot read $FREQ_FILE.${NC}" >&2
    echo "The kernel did not advertise a discrete frequency ladder." >&2
    echo "Some drivers (intel_pstate in active mode) do not expose one." >&2
    exit 1
fi

# Build an ascending list of MHz values the hardware actually offers.
ALL_FREQS_MHZ=()
for khz in $(cat "$FREQ_FILE"); do
    ALL_FREQS_MHZ+=($((khz / 1000)))
done
# Sort ascending
IFS=$'\n' ALL_FREQS_MHZ=($(printf '%s\n' "${ALL_FREQS_MHZ[@]}" | sort -n)); unset IFS

MIN_FREQ_MHZ="${ALL_FREQS_MHZ[0]}"
MAX_FREQ_MHZ="${ALL_FREQS_MHZ[${#ALL_FREQS_MHZ[@]}-1]}"

# ---------- discover a temperature sensor ----------
# Prefer sensors whose hwmon 'name' matches known CPU sensors,
# then fall back to the first readable temp input.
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
    # Fallback: any readable temp*_input
    for t in /sys/class/hwmon/hwmon*/temp*_input; do
        [ -r "$t" ] || continue
        TEMP_PATH="$t"
        break
    done
fi

if [ -z "$TEMP_PATH" ]; then
    echo -e "${RED}Error: no readable temperature sensor found under /sys/class/hwmon.${NC}" >&2
    echo "Load a hwmon driver for your CPU (k10temp, coretemp, zenpower, etc.)." >&2
    exit 1
fi

# ---------- discover a usable governor ----------
GOV_FILE="/sys/devices/system/cpu/cpu${CORES[0]}/cpufreq/scaling_available_governors"
GOVERNOR=""
if [ -r "$GOV_FILE" ]; then
    for g in userspace schedutil powersave; do
        if grep -qw "$g" "$GOV_FILE"; then
            GOVERNOR="$g"
            break
        fi
    done
fi

if [ -z "$GOVERNOR" ]; then
    echo -e "${RED}Error: no usable cpufreq governor found.${NC}" >&2
    echo "Looked for: userspace, schedutil, powersave." >&2
    echo "Check the contents of $GOV_FILE." >&2
    exit 1
fi

# The script only writes scaling_setspeed if the userspace governor
# is available; otherwise it relies on min==max to pin the frequency.
USE_SETSPEED=0
if [ "$GOVERNOR" = "userspace" ]; then
    USE_SETSPEED=1
fi

# ---------- logging ----------
LOG_DIR="/var/log/thermal_manager"
mkdir -p "$LOG_DIR"
EVENT_LOG="$LOG_DIR/events.log"
SCORE_LOG="$LOG_DIR/scores.log"

# ---------- score tables ----------
# SCORES is keyed by MHz. STABLE_COUNT is keyed by MHz.
declare -A SCORES
declare -A STABLE_COUNT
for f in "${ALL_FREQS_MHZ[@]}"; do
    SCORES[$f]=10
    STABLE_COUNT[$f]=0
done

CURRENT_FREQ="$MIN_FREQ_MHZ"
TEMP=0

# ---------- helpers ----------
get_actual_freq_mhz() {
    local khz
    khz=$(cat "/sys/devices/system/cpu/cpu${CORES[0]}/cpufreq/scaling_cur_freq" 2>/dev/null || echo 0)
    echo $((khz / 1000))
}

freq_to_ghz() {
    awk -v f="$1" 'BEGIN { printf "%.2f", f/1000 }'
}

update_score() {
    local freq=$1 delta=$2
    [ -n "${SCORES[$freq]:-}" ] || return
    local new=$((SCORES[$freq] + delta))
    (( new < 0 )) && new=0
    (( new > 20 )) && new=20
    SCORES[$freq]=$new
    echo "[$(date '+%H:%M:%S')] Score: ${freq}MHz -> ${new} (${delta})" >> "$SCORE_LOG"
}

# Highest frequency in the ladder whose score is at least 5.
get_safe_max_freq() {
    local i f
    for (( i=${#ALL_FREQS_MHZ[@]}-1; i>=0; i-- )); do
        f="${ALL_FREQS_MHZ[$i]}"
        if [ "${SCORES[$f]}" -ge 5 ]; then
            echo "$f"
            return
        fi
    done
    echo "$MIN_FREQ_MHZ"
}

# Step to the next frequency up/down from a given MHz value.
next_freq_up() {
    local cur=$1 i
    for (( i=0; i<${#ALL_FREQS_MHZ[@]}; i++ )); do
        if [ "${ALL_FREQS_MHZ[$i]}" -gt "$cur" ]; then
            echo "${ALL_FREQS_MHZ[$i]}"
            return
        fi
    done
    echo "$cur"
}

next_freq_down() {
    local cur=$1 i
    for (( i=${#ALL_FREQS_MHZ[@]}-1; i>=0; i-- )); do
        if [ "${ALL_FREQS_MHZ[$i]}" -lt "$cur" ]; then
            echo "${ALL_FREQS_MHZ[$i]}"
            return
        fi
    done
    echo "$MIN_FREQ_MHZ"
}

set_freq() {
    local freq_mhz=$1 reason=$2
    local khz=$((freq_mhz * 1000))

    if [ "$CURRENT_FREQ" = "$freq_mhz" ]; then
        STABLE_COUNT[$freq_mhz]=$(( ${STABLE_COUNT[$freq_mhz]:-0} + 1 ))
        return 0
    fi

    local old=$CURRENT_FREQ

    local cpu
    for cpu in "${CORES[@]}"; do
        local base="/sys/devices/system/cpu/cpu${cpu}/cpufreq"
        echo "$khz" > "$base/scaling_min_freq" 2>/dev/null
        echo "$khz" > "$base/scaling_max_freq" 2>/dev/null
        echo "$GOVERNOR" > "$base/scaling_governor" 2>/dev/null
        if [ "$USE_SETSPEED" -eq 1 ]; then
            echo "$khz" > "$base/scaling_setspeed" 2>/dev/null
        fi
    done

    CURRENT_FREQ=$freq_mhz
    STABLE_COUNT[$freq_mhz]=0

    echo -e "${CYAN}[$(date '+%H:%M:%S')] ${old}MHz -> ${freq_mhz}MHz (${TEMP}C) - ${reason}${NC}"
    echo "[$(date '+%H:%M:%S')] ${old} -> ${freq_mhz} (${TEMP}C) - ${reason}" >> "$EVENT_LOG"
}

cleanup() {
    echo ""
    echo -e "${YELLOW}========================================${NC}"
    echo -e "${YELLOW}  THERMAL MANAGER SHUTDOWN${NC}"
    echo -e "${YELLOW}========================================${NC}"
    echo -e "${BLUE}Final scores:${NC}"
    for f in "${ALL_FREQS_MHZ[@]}"; do
        echo "  ${f}MHz: ${SCORES[$f]}/20"
    done
    echo -e "${BLUE}Logs: ${LOG_DIR}${NC}"

    echo -e "${YELLOW}Restoring dynamic frequency range...${NC}"
    local cpu
    for cpu in "${CORES[@]}"; do
        local base="/sys/devices/system/cpu/cpu${cpu}/cpufreq"
        echo "$((MIN_FREQ_MHZ * 1000))" > "$base/scaling_min_freq" 2>/dev/null
        echo "$((MAX_FREQ_MHZ * 1000))" > "$base/scaling_max_freq" 2>/dev/null
        # Prefer schedutil on exit if available, else whatever we used.
        if [ -r "$base/scaling_available_governors" ] &&
           grep -qw schedutil "$base/scaling_available_governors"; then
            echo schedutil > "$base/scaling_governor" 2>/dev/null
        else
            echo "$GOVERNOR" > "$base/scaling_governor" 2>/dev/null
        fi
    done
    echo -e "${GREEN}Done.${NC}"
    exit 0
}

trap cleanup INT TERM

# ---------- startup banner ----------
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}  qqThermalManager${NC}"
echo -e "${GREEN}========================================${NC}"
echo -e "${BLUE}Cores:        ${CORES[*]}${NC}"
echo -e "${BLUE}Frequency ladder: ${MIN_FREQ_MHZ}-${MAX_FREQ_MHZ} MHz (${#ALL_FREQS_MHZ[@]} steps)${NC}"
echo -e "${BLUE}Temperature:  ${TEMP_PATH}${NC}"
echo -e "${BLUE}Governor:     ${GOVERNOR}${NC}"
echo -e "${YELLOW}Press Ctrl+C to stop${NC}"
echo ""

sleep 1

# ---------- main loop ----------
while true; do
    clear
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}  qqThermalManager${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""

    TEMP_RAW=$(cat "$TEMP_PATH" 2>/dev/null || echo "")
    if [ -n "$TEMP_RAW" ]; then
        TEMP=$(awk -v t="$TEMP_RAW" 'BEGIN { printf "%.1f", t/1000 }')
        if awk -v t="$TEMP" -v d="$TEMP_CRITICAL" 'BEGIN{exit !(t>=d)}'; then
            TEMP_COLOR="$RED"; TEMP_ICON="!"
        elif awk -v t="$TEMP" -v d="$TEMP_DANGER" 'BEGIN{exit !(t>=d)}'; then
            TEMP_COLOR="$YELLOW"; TEMP_ICON="!"
        elif awk -v t="$TEMP" -v d="$TEMP_MAX_SAFE" 'BEGIN{exit !(t>=d)}'; then
            TEMP_COLOR="$BLUE"; TEMP_ICON="~"
        else
            TEMP_COLOR="$GREEN"; TEMP_ICON="-"
        fi
        echo -e "${TEMP_COLOR}[${TEMP_ICON}] Temperature: ${TEMP}C${NC}"
    else
        TEMP=0
        echo -e "${RED}Warning: cannot read temperature from ${TEMP_PATH}${NC}"
    fi

    ACTUAL=$(get_actual_freq_mhz)
    echo -e "${GREEN}Actual frequency: ${ACTUAL} MHz ($(freq_to_ghz "$ACTUAL") GHz)${NC}"
    echo -e "${GREEN}Target frequency: ${CURRENT_FREQ} MHz${NC}"
    echo -e "${BLUE}Stable for: ${STABLE_COUNT[$CURRENT_FREQ]:-0} checks${NC}"
    echo ""

    echo -e "${PURPLE}Frequency scores:${NC}"
    for f in "${ALL_FREQS_MHZ[@]}"; do
        s=${SCORES[$f]}
        if [ "$s" -ge 12 ]; then c="$GREEN"; st="+"; 
        elif [ "$s" -ge 8 ]; then c="$YELLOW"; st="="; 
        else c="$RED"; st="-"; fi

        marker=""
        [ "$f" = "$CURRENT_FREQ" ] && marker=" <- target"
        [ "$f" = "$ACTUAL" ] && marker=" <- actual"

        bar=""
        for ((i=0;i<s;i++)); do bar="${bar}#"; done
        for ((i=s;i<20;i++)); do bar="${bar}."; done

        echo -e "  ${c}${st} ${f}MHz: ${s}/20 ${bar}${marker}${NC}"
    done

    echo ""
    SAFE_MAX=$(get_safe_max_freq)
    echo -e "${GREEN}Safe max for ${TEMP}C: ${SAFE_MAX} MHz${NC}"
    echo ""

    echo -e "${YELLOW}Recent events:${NC}"
    tail -3 "$EVENT_LOG" 2>/dev/null | while read -r line; do echo "  $line"; done
    echo ""

    # ---------- decision logic (preserved from your original) ----------
    SAFE_MAX=$(get_safe_max_freq)

    if awk -v t="$TEMP" -v d="$TEMP_CRITICAL" 'BEGIN{exit !(t>=d)}'; then
        update_score "$CURRENT_FREQ" -5
        set_freq "$(next_freq_down "$(next_freq_down "$CURRENT_FREQ")")" "critical (${TEMP}C)"
        sleep "$SCAN_INTERVAL"
        continue
    fi

    if awk -v t="$TEMP" -v d="$TEMP_DANGER" 'BEGIN{exit !(t>=d)}'; then
        update_score "$CURRENT_FREQ" -3
        if [ "$CURRENT_FREQ" -gt "$SAFE_MAX" ] || [ "$CURRENT_FREQ" -gt "$MIN_FREQ_MHZ" ]; then
            set_freq "$(next_freq_down "$CURRENT_FREQ")" "danger (${TEMP}C)"
        fi
        sleep "$SCAN_INTERVAL"
        continue
    fi

    if awk -v t="$TEMP" -v d="$TEMP_MAX_SAFE" 'BEGIN{exit !(t>=d)}'; then
        [ "$CURRENT_FREQ" -gt "$MIN_FREQ_MHZ" ] && update_score "$CURRENT_FREQ" -1
        if [ "$CURRENT_FREQ" -lt "$SAFE_MAX" ]; then
            nxt=$(next_freq_up "$CURRENT_FREQ")
            if [ "$nxt" -le "$SAFE_MAX" ] && [ "${SCORES[$nxt]}" -ge 5 ]; then
                set_freq "$nxt" "warm: step up (${TEMP}C)"
            fi
        elif [ "$CURRENT_FREQ" -gt "$SAFE_MAX" ]; then
            set_freq "$(next_freq_down "$CURRENT_FREQ")" "warm: step down (${TEMP}C)"
        fi
        sleep "$SCAN_INTERVAL"
        continue
    fi

    # Cool branch
    update_score "$CURRENT_FREQ" 2
    if [ "$CURRENT_FREQ" -lt "$SAFE_MAX" ]; then
        nxt=$(next_freq_up "$CURRENT_FREQ")
        if [ "$nxt" -le "$SAFE_MAX" ] && [ "${SCORES[$nxt]}" -ge 5 ]; then
            set_freq "$nxt" "cool: step up (${TEMP}C)"
        fi
    elif [ "$CURRENT_FREQ" -lt "$MAX_FREQ_MHZ" ] && [ "${SCORES[$MAX_FREQ_MHZ]}" -ge 5 ]; then
        set_freq "$MAX_FREQ_MHZ" "cool: trying max (${TEMP}C)"
    else
        STABLE_COUNT[$CURRENT_FREQ]=$(( ${STABLE_COUNT[$CURRENT_FREQ]:-0} + 1 ))
        if [ "${STABLE_COUNT[$CURRENT_FREQ]}" -ge 5 ] && [ "$CURRENT_FREQ" -lt "$MAX_FREQ_MHZ" ]; then
            if [ "${SCORES[$MAX_FREQ_MHZ]}" -ge 4 ]; then
                set_freq "$MAX_FREQ_MHZ" "cool: stable to max (${TEMP}C)"
            fi
        fi
    fi

    sleep "$SCAN_INTERVAL"
done
