#!/bin/bash
# ============================================================
# qqStressCpu2 - CPU stress test for thermal characterization
#
# Drives every online core to full load so that qqThermalManager
# can learn the thermal ceiling of the machine. Run the two
# together: start qqThermalManager first, then qqStressCpu2.
# The manager will step the frequency down as the temperature
# rises, and the scoring it builds during the stress run is what
# it uses afterward to pick a safe operating point.
#
# Usage: sudo ./qqStressCpu2
# Stop with Ctrl+C.
#
# Requirements: bash, coreutils, nproc. Root is not strictly
# required for the stress loop itself, but running under sudo
# keeps the environment consistent with qqThermalManager.
# ============================================================

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}Error: run qqStressCpu2 with sudo so it shares the${NC}" >&2
    echo -e "${RED}environment of qqThermalManager.${NC}" >&2
    exit 1
fi

CORES=$(nproc)
if [ -z "$CORES" ] || [ "$CORES" -lt 1 ]; then
    echo -e "${RED}Error: nproc returned an invalid core count.${NC}" >&2
    exit 1
fi

# Discover a temperature sensor the same way qqThermalManager does,
# so the live readout matches what the manager is seeing. If none
# is found, the stress test still runs; it just omits the readout.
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

PIDS=()

cleanup() {
    echo ""
    echo -e "${YELLOW}Stopping stress test...${NC}"
    for pid in "${PIDS[@]}"; do
        kill -9 "$pid" 2>/dev/null
    done
    # Remove any stray children from the subshells.
    pkill -9 -P $$ 2>/dev/null || true
    echo -e "${GREEN}All stress workers stopped.${NC}"
    exit 0
}
trap cleanup INT TERM

echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}  qqStressCpu2${NC}"
echo -e "${BLUE}========================================${NC}"
echo -e "${GREEN}Cores to stress: ${CORES}${NC}"
if [ -n "$TEMP_PATH" ]; then
    echo -e "${GREEN}Temperature sensor: ${TEMP_PATH}${NC}"
else
    echo -e "${YELLOW}No temperature sensor found; live temperature will be omitted.${NC}"
fi
echo -e "${YELLOW}Pair with qqThermalManager for an accurate thermal reading.${NC}"
echo -e "${YELLOW}Press Ctrl+C to stop.${NC}"
echo ""

# One busy loop per core. The loop body is intentionally empty;
# the point is to keep the core in the running state so the
# scheduler holds it at the highest frequency the governor allows.
for i in $(seq "$CORES"); do
    ( while :; do :; done ) &
    PIDS+=($!)
    echo -e "${GREEN}[core $i] started (pid $!)${NC}"
done

echo ""
echo -e "${YELLOW}All cores stressed. Monitoring...${NC}"
echo ""

while true; do
    # Load average over 1 minute, normalised to the core count.
    load=$(awk '{print $1}' /proc/loadavg)
    load_pct=$(awk -v l="$load" -v c="$CORES" 'BEGIN { printf "%.0f", (l/c)*100 }')

    line="Load: ${load_pct}%"

    if [ -n "$TEMP_PATH" ]; then
        raw=$(cat "$TEMP_PATH" 2>/dev/null || echo "")
        if [ -n "$raw" ]; then
            t=$(awk -v v="$raw" 'BEGIN { printf "%.1f", v/1000 }')
            line="${line}  |  Temp: ${t}C"
        fi
    fi

    printf '\r\033[K%s  |  Running...' "$line"
    sleep 1
done
