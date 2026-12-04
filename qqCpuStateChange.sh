#!/bin/bash
# ============================================================
# qqCpuStateChange - lock the CPU to a known-safe frequency
#
# Run this after qqThermalManager has completed a stress test
# and you know which frequency is thermally safe on this
# machine. It pins every online core to that frequency so the
# CPU cannot drift back to a higher clock that overheats.
#
# Usage:
#   sudo ./qqCpuStateChange <MHz>
#   sudo ./qqCpuStateChange --list
#   sudo ./qqCpuStateChange --restore
#
# --list     print the frequency ladder the hardware offers
# --restore  return to the full dynamic range and schedutil
#
# The frequency you pass must be one the hardware advertises
# in scaling_available_frequencies. The script refuses to
# write a value that is not in the ladder.
# ============================================================

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}Error: qqCpuStateChange must be run with sudo.${NC}" >&2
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
    exit 1
fi

# ---------- discover the frequency ladder ----------
FREQ_FILE="/sys/devices/system/cpu/cpu${CORES[0]}/cpufreq/scaling_available_frequencies"
if [ ! -r "$FREQ_FILE" ]; then
    echo -e "${RED}Error: cannot read $FREQ_FILE.${NC}" >&2
    echo "This system does not advertise a discrete frequency ladder." >&2
    exit 1
fi

ALL_FREQS_MHZ=()
for khz in $(cat "$FREQ_FILE"); do
    ALL_FREQS_MHZ+=($((khz / 1000)))
done
IFS=$'\n' ALL_FREQS_MHZ=($(printf '%s\n' "${ALL_FREQS_MHZ[@]}" | sort -n)); unset IFS

MIN_MHZ="${ALL_FREQS_MHZ[0]}"
MAX_MHZ="${ALL_FREQS_MHZ[${#ALL_FREQS_MHZ[@]}-1]}"

# ---------- discover a governor ----------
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
    echo -e "${RED}Error: no usable governor found.${NC}" >&2
    exit 1
fi

USE_SETSPEED=0
[ "$GOVERNOR" = "userspace" ] && USE_SETSPEED=1

# ---------- helpers ----------
apply_freq() {
    local mhz=$1
    local khz=$((mhz * 1000))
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
}

restore_dynamic() {
    local min_khz=$((MIN_MHZ * 1000))
    local max_khz=$((MAX_MHZ * 1000))
    local cpu
    for cpu in "${CORES[@]}"; do
        local base="/sys/devices/system/cpu/cpu${CORES[0]}/cpufreq"
        base="/sys/devices/system/cpu/cpu${cpu}/cpufreq"
        echo "$min_khz" > "$base/scaling_min_freq" 2>/dev/null
        echo "$max_khz" > "$base/scaling_max_freq" 2>/dev/null
        if [ -r "$base/scaling_available_governors" ] &&
           grep -qw schedutil "$base/scaling_available_governors"; then
            echo schedutil > "$base/scaling_governor" 2>/dev/null
        else
            echo "$GOVERNOR" > "$base/scaling_governor" 2>/dev/null
        fi
    done
}

# ---------- argument handling ----------
case "${1:-}" in
    --list)
        echo "Frequency ladder for this machine:"
        for f in "${ALL_FREQS_MHZ[@]}"; do
            marker=""
            [ "$f" = "$MIN_MHZ" ] && marker=" (min)"
            [ "$f" = "$MAX_MHZ" ] && marker=" (max)"
            printf "  %4d MHz%s\n" "$f" "$marker"
        done
        exit 0
        ;;
    --restore)
        echo -e "${BLUE}Restoring dynamic frequency range...${NC}"
        restore_dynamic
        echo -e "${GREEN}Done. Range is now ${MIN_MHZ}-${MAX_MHZ} MHz with ${GOVERNOR} fallback.${NC}"
        exit 0
        ;;
    ""|--help|-h)
        echo "Usage: sudo $0 <MHz>"
        echo "       sudo $0 --list"
        echo "       sudo $0 --restore"
        exit 2
        ;;
esac

if ! [[ "$1" =~ ^[0-9]+$ ]]; then
    echo -e "${RED}Error: '$1' is not a whole number of MHz.${NC}" >&2
    exit 1
fi

TARGET_MHZ="$1"

# Validate against the advertised ladder.
found=0
for f in "${ALL_FREQS_MHZ[@]}"; do
    [ "$f" = "$TARGET_MHZ" ] && found=1 && break
done

if [ "$found" -eq 0 ]; then
    echo -e "${RED}Error: ${TARGET_MHZ} MHz is not in the frequency ladder.${NC}" >&2
    echo "Allowed values (from scaling_available_frequencies):" >&2
    echo "  ${ALL_FREQS_MHZ[*]}" >&2
    exit 1
fi

echo -e "${BLUE}Locking all cores to ${TARGET_MHZ} MHz...${NC}"
apply_freq "$TARGET_MHZ"

# Verify.
actual=$(cat "/sys/devices/system/cpu/cpu${CORES[0]}/cpufreq/scaling_cur_freq" 2>/dev/null || echo 0)
actual_mhz=$((actual / 1000))
if [ "$actual_mhz" = "$TARGET_MHZ" ]; then
    echo -e "${GREEN}Locked. cpu${CORES[0]} is reporting ${actual_mhz} MHz.${NC}"
else
    echo -e "${YELLOW}Wrote ${TARGET_MHZ} MHz, but cpu${CORES[0]} reports ${actual_mhz} MHz.${NC}"
    echo "The CPU may be idle and reporting its current clock rather than the cap."
    echo "Check the cap with:"
    echo "  cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq"
fi

echo ""
echo -e "${BLUE}To undo: sudo $0 --restore${NC}"
