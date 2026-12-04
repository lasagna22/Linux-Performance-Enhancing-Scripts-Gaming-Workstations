#!/bin/sh
# ============================================================
# powerfix - portable battery/AC diagnostics & recovery
#
# Works on any Linux system that exposes power supplies through
# /sys/class/power_supply, which includes laptops from essentially
# every vendor and desktops with a UPS or battery-backed HID.
#
# Usage: powerfix {status|monitor|log [file]|fix|help}
#
# Requirements:
#   - /sys/class/power_supply must exist (standard on Linux)
#   - For 'fix': root privileges and ACPI ac/battery drivers
# ============================================================

set -u

# ---------- discovery ----------
# Find every power supply node and classify it by its 'type' file.
# We do not assume node names like AC, ACAD, BAT0, BAT1. Vendor
# names vary, but the 'type' file is standardized by the kernel.
detect_nodes() {
    AC_NODES=""
    BAT_NODES=""

    if [ ! -d /sys/class/power_supply ]; then
        echo "Error: /sys/class/power_supply does not exist." >&2
        echo "This system does not expose power supply information to userspace." >&2
        exit 1
    fi

    for d in /sys/class/power_supply/*/; do
        [ -e "$d" ] || continue
        name=$(basename "$d")
        type=$(cat "$d/type" 2>/dev/null || echo "")
        case "$type" in
            Mains|UPS)   AC_NODES="$AC_NODES $name" ;;
            Battery)     BAT_NODES="$BAT_NODES $name" ;;
        esac
    done

    # Trim leading spaces
    AC_NODES="${AC_NODES# }"
    BAT_NODES="${BAT_NODES# }"
}

# Some batteries expose energy_* (watt-hours), others charge_*
# (amp-hours). Pick whichever pair exists for this node.
prop() {
    local node="$1" base="$2"
    for prefix in energy charge; do
        if [ -f "/sys/class/power_supply/$node/${prefix}_${base}" ]; then
            echo "/sys/class/power_supply/$node/${prefix}_${base}"
            return 0
        fi
    done
    return 1
}

read_prop() {
    local f
    f=$(prop "$1" "$2") || { echo "n/a"; return; }
    cat "$f" 2>/dev/null || echo "n/a"
}

# ---------- status ----------
cmd_status() {
    detect_nodes

    echo "== Power supplies detected =="
    if [ -z "$AC_NODES" ] && [ -z "$BAT_NODES" ]; then
        echo "  No AC or battery nodes found."
        echo "  This is normal on many desktops and on some VMs."
        return 0
    fi

    [ -n "$AC_NODES" ]  && echo "  AC node(s)  : $AC_NODES"
    [ -n "$BAT_NODES" ] && echo "  BAT node(s) : $BAT_NODES"
    echo

    for node in $AC_NODES; do
        online=$(cat "/sys/class/power_supply/$node/online" 2>/dev/null)
        echo "AC [$node] online : ${online:-n/a}"
    done

    for node in $BAT_NODES; do
        status=$(cat "/sys/class/power_supply/$node/status" 2>/dev/null)
        cap=$(cat "/sys/class/power_supply/$node/capacity" 2>/dev/null)
        now=$(read_prop "$node" now)
        full=$(read_prop "$node" full)
        volt=$(cat "/sys/class/power_supply/$node/voltage_now" 2>/dev/null)
        cycles=$(cat "/sys/class/power_supply/$node/cycle_count" 2>/dev/null)

        echo "BAT [$node]"
        echo "  status : ${status:-n/a}"
        echo "  capacity: ${cap:-n/a}%"
        echo "  energy : ${now} / ${full}"
        echo "  voltage: ${volt:-n/a}"
        echo "  cycles : ${cycles:-n/a}"
    done
}

# ---------- monitor ----------
cmd_monitor() {
    detect_nodes

    if [ -z "$AC_NODES" ]; then
        echo "Error: no AC (Mains/UPS) node found. Nothing to monitor." >&2
        echo "If this is a desktop with no UPS, 'powerfix monitor' has nothing to watch." >&2
        exit 1
    fi
    if [ -z "$BAT_NODES" ]; then
        echo "Error: no battery node found. Nothing to monitor." >&2
        exit 1
    fi

    # Use the first AC and first battery for the live line.
    AC_NODE=$(echo "$AC_NODES"  | awk '{print $1}')
    BAT_NODE=$(echo "$BAT_NODES" | awk '{print $1}')

    last_ac=""
    events=0
    echo "Monitoring power state. Ctrl-C to stop."
    echo "Watching AC: $AC_NODE   BAT: $BAT_NODE"
    echo

    while true; do
        ac=$(cat "/sys/class/power_supply/$AC_NODE/online" 2>/dev/null)
        st=$(cat "/sys/class/power_supply/$BAT_NODE/status" 2>/dev/null)
        cap=$(cat "/sys/class/power_supply/$BAT_NODE/capacity" 2>/dev/null)
        now=$(read_prop "$BAT_NODE" now)
        full=$(read_prop "$BAT_NODE" full)
        volt=$(cat "/sys/class/power_supply/$BAT_NODE/voltage_now" 2>/dev/null)

        pct=""
        if [ "$now" != "n/a" ] && [ "$full" != "n/a" ] && [ "${full:-0}" -gt 0 ] 2>/dev/null; then
            pct=$(( now * 100 / full ))
        fi

        printf '\r\033[K'
        printf 'AC=%s  %-12s  cap=%s%%  e=%s/%s (%s%%)  V=%s  events=%d' \
            "$ac" "$st" "$cap" "$now" "$full" "$pct" "$volt" "$events"

        if [ -n "$last_ac" ] && [ "$ac" != "$last_ac" ]; then
            events=$((events+1))
            printf '\n[event %d] AC changed: %s -> %s @ %s\n' \
                "$events" "$last_ac" "$ac" "$(date '+%H:%M:%S')"
        fi
        last_ac="$ac"

        sleep 1
    done
}

# ---------- log ----------
cmd_log() {
    detect_nodes
    [ -z "$AC_NODES" ]  && { echo "Error: no AC node found." >&2;  exit 1; }
    [ -z "$BAT_NODES" ] && { echo "Error: no battery node found." >&2; exit 1; }

    AC_NODE=$(echo "$AC_NODES"  | awk '{print $1}')
    BAT_NODE=$(echo "$BAT_NODES" | awk '{print $1}')

    logfile="${1:-$HOME/powerfix-$(date +%Y%m%d-%H%M%S).log}"
    echo "Logging to $logfile  (Ctrl-C to stop)"
    echo "timestamp,ac_online,bat_status,capacity,energy_now,energy_full,voltage_now" > "$logfile"

    while true; do
        ts=$(date '+%Y-%m-%d %H:%M:%S')
        ac=$(cat "/sys/class/power_supply/$AC_NODE/online" 2>/dev/null)
        st=$(cat "/sys/class/power_supply/$BAT_NODE/status" 2>/dev/null)
        cap=$(cat "/sys/class/power_supply/$BAT_NODE/capacity" 2>/dev/null)
        now=$(read_prop "$BAT_NODE" now)
        full=$(read_prop "$BAT_NODE" full)
        volt=$(cat "/sys/class/power_supply/$BAT_NODE/voltage_now" 2>/dev/null)
        echo "$ts,$ac,$st,$cap,$now,$full,$volt" >> "$logfile"
        sleep 5
    done
}

# ---------- fix ----------
cmd_fix() {
    echo "== powerfix recovery =="
    echo
    echo "This will:"
    echo "  1. Unbind/rebind the ACPI AC + battery drivers (soft EC poke)"
    echo "  2. Show you the current state"
    echo "  3. Offer a hard EC reset if the soft poke did not help"
    echo
    printf "Continue? [y/N] "
    read ans
    case "$ans" in
        y|Y) ;;
        *) echo "Aborted."; exit 0 ;;
    esac

    detect_nodes
    echo
    echo "[1/3] Current state:"
    cmd_status
    echo

    # Only attempt the rebind if the ACPI driver directories exist.
    did_poke=0
    for drv in ac battery; do
        if [ -d "/sys/bus/acpi/drivers/$drv" ]; then
            for dev in /sys/bus/acpi/drivers/$drv/*; do
                [ -e "$dev" ] || continue
                base=$(basename "$dev")
                echo "  unbind $drv/$base"
                echo "$base" | sudo tee "/sys/bus/acpi/drivers/$drv/unbind" >/dev/null 2>&1
                sleep 1
                echo "  bind   $drv/$base"
                echo "$base" | sudo tee "/sys/bus/acpi/drivers/$drv/bind" >/dev/null 2>&1
            done
            did_poke=1
        fi
    done

    if [ "$did_poke" -eq 0 ]; then
        echo "  No ACPI ac/battery driver directories found; skipping soft poke."
        echo "  This system may use a different power supply driver."
    fi

    sleep 2

    echo
    echo "[2/3] New state:"
    cmd_status
    echo

    ac_online=""
    if [ -n "$AC_NODES" ]; then
        first_ac=$(echo "$AC_NODES" | awk '{print $1}')
        ac_online=$(cat "/sys/class/power_supply/$first_ac/online" 2>/dev/null)
    fi

    if [ "$ac_online" = "1" ]; then
        echo "AC now detected. Done."
    else
        echo "AC still not detected (or no AC node exists)."
        echo
        echo "Hard EC reset (try this if the soft poke did not help):"
        echo "  1. Shut down completely"
        echo "  2. Unplug the charger"
        echo "  3. Hold the power button 45-60 seconds"
        echo "  4. Plug the charger back in (while off)"
        echo "  5. Boot and re-check with:  powerfix status"
    fi
}

# ---------- dispatch ----------
case "${1:-help}" in
    status)  cmd_status ;;
    monitor) cmd_monitor ;;
    log)     cmd_log "${2:-}" ;;
    fix)     cmd_fix ;;
    help|*)
        cat <<EOF
powerfix - portable battery/AC diagnostics & recovery

Usage: powerfix <command>

Commands:
  status          One-shot summary of AC + battery state
  monitor         Live dashboard, detects plug/unplug events
  log [file]      Log power state every 5s (default: ~/powerfix-<ts>.log)
  fix             Soft EC poke + recovery guidance (needs sudo)
  help            This message

Detection:
  AC nodes are found by 'type' = Mains or UPS.
  Battery nodes are found by 'type' = Battery.
  Both energy_* (watt-hours) and charge_* (amp-hours) batteries
  are supported. Node names are not assumed.
EOF
        ;;
esac
