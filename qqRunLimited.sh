#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# cgroup-limiter
#
# Run a command with hard limits on physical RAM, swap/VRAM,
# and aggregate CPU time using Linux cgroup v2.
#
# Usage:
#   sudo ./cgroup-limiter RAM_LIMIT SWAP_LIMIT CPU_CORES CPU_PERCENT_PER_CORE COMMAND [ARG...]
#
# Examples:
#   sudo ./cgroup-limiter 2G 1G 2 80 wine "Downloads/games/Dead Space 2/deadspace2.exe"
#   sudo ./cgroup-limiter 4G 0 4 100 ./some-app
#
# Each invocation gets its own cgroup, named after the command
# being run (memlimit-<name>), with a numeric suffix if needed
# (memlimit-<name>-1, memlimit-<name>-2, ...). This allows
# multiple limited programs to run at the same time.
# ============================================================

CGROUP_BASE="memlimit"
CPU_PERIOD=100000

usage() {
    cat >&2 <<'EOF'
Usage:
  sudo ./cgroup-limiter RAM_LIMIT SWAP_LIMIT CPU_CORES CPU_PERCENT_PER_CORE COMMAND [ARG...]

Arguments:
  RAM_LIMIT              Physical memory cap (bytes, or K/M/G suffix).
  SWAP_LIMIT             Swap cap (same format). Use 0 to forbid swap.
  CPU_CORES              Number of CPU cores on this machine.
  CPU_PERCENT_PER_CORE   Per-core CPU cap, 1 to 100.
  COMMAND [ARG...]       Program to run and its arguments.

Example:
  sudo ./cgroup-limiter 2G 1G 2 80 wine game.exe
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

if [[ $# -lt 5 ]]; then
    usage
    exit 2
fi

RAM_INPUT="$1"
SWAP_INPUT="$2"
CPU_CORES="$3"
CPU_PERCENT_PER_CORE="$4"
shift 4
COMMAND=( "$@" )

if [[ $EUID -ne 0 ]]; then
    die "this script must be run with sudo. Re-run it as: sudo $0 ..."
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    die "could not determine the non-root user who invoked sudo. Run the script with sudo from your normal account, not from a root shell."
fi

TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_GID="$(id -g "$TARGET_USER")"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

if [[ -z "$TARGET_HOME" ]]; then
    die "could not find a home directory for user '$TARGET_USER'. Check that the account exists in /etc/passwd."
fi

to_bytes() {
    local input="$1"
    local number unit multiplier

    if [[ ! "$input" =~ ^([0-9]+([.][0-9]+)?)([KMGkmg])?[Bb]?$ ]]; then
        die "invalid memory value '$input'. Use a whole number of bytes, or a K/M/G suffix (for example: 512M, 2G, 4096)."
    fi

    number="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[3]:-}"
    unit="${unit^^}"

    case "$unit" in
        K) multiplier=1024 ;;
        M) multiplier=$((1024 * 1024)) ;;
        G) multiplier=$((1024 * 1024 * 1024)) ;;
        *) multiplier=1 ;;
    esac

    awk -v n="$number" -v m="$multiplier" 'BEGIN { printf "%.0f\n", n * m }'
}

if [[ ! "$CPU_CORES" =~ ^[1-9][0-9]*$ ]]; then
    die "CPU_CORES must be a positive whole number (for example: 1, 2, 4). You passed '$CPU_CORES'."
fi

if [[ ! "$CPU_PERCENT_PER_CORE" =~ ^[0-9]+$ ]] ||
   (( CPU_PERCENT_PER_CORE < 1 || CPU_PERCENT_PER_CORE > 100 )); then
    die "CPU_PERCENT_PER_CORE must be a whole percentage from 1 to 100. You passed '$CPU_PERCENT_PER_CORE'."
fi

RAM_BYTES="$(to_bytes "$RAM_INPUT")"
SWAP_BYTES="$(to_bytes "$SWAP_INPUT")"

# quota = cores x percent-per-core x 1000 microseconds
CPU_QUOTA=$(( CPU_CORES * CPU_PERCENT_PER_CORE * 1000 ))

# ------------------------------------------------------------
# Derive a unique cgroup name from the command being run.
# Base name = last path component of the command, sanitized to
# a cgroup-safe string. If that name is already in use, append
# -1, -2, ... until a free name is found.
# ------------------------------------------------------------
sanitize_name() {
    local raw="$1"
    raw="${raw##*/}"                       # strip directory
    raw="${raw%.*}"                        # strip extension
    raw="$(printf '%s' "$raw" | tr -c 'A-Za-z0-9_-' '-')"
    raw="${raw#-}"                         # trim leading hyphen
    raw="${raw%-}"                         # trim trailing hyphen
    printf '%s' "$raw"
}

NAME_PART="$(sanitize_name "${COMMAND[0]}")"
[[ -z "$NAME_PART" ]] && NAME_PART="app"

# Try memlimit-<name>, then memlimit-<name>-1, -2, ...
CGROUP_NAME="${CGROUP_BASE}-${NAME_PART}"
CGROUP_PATH="/sys/fs/cgroup/$CGROUP_NAME"

if [[ -e "$CGROUP_PATH" ]]; then
    counter=1
    while [[ -e "/sys/fs/cgroup/${CGROUP_BASE}-${NAME_PART}-${counter}" ]]; do
        counter=$((counter + 1))
        if (( counter > 99 )); then
            die "could not find a free cgroup name for '$NAME_PART' after 99 attempts. Remove stale cgroups under /sys/fs/cgroup/${CGROUP_BASE}-* and try again."
        fi
    done
    CGROUP_NAME="${CGROUP_BASE}-${NAME_PART}-${counter}"
    CGROUP_PATH="/sys/fs/cgroup/$CGROUP_NAME"
fi

COMMAND_DISPLAY="$(printf '%q ' "${COMMAND[@]}")"

echo "RAM limit:  $RAM_INPUT ($RAM_BYTES bytes)"
echo "Swap limit: $SWAP_INPUT ($SWAP_BYTES bytes)"
echo "CPU limit:  $CPU_CORES cores at up to $CPU_PERCENT_PER_CORE% each"
echo "            quota $CPU_QUOTA / period $CPU_PERIOD"
echo "Run as:     $TARGET_USER"
echo "Cgroup:     $CGROUP_NAME"
echo "Command:    $COMMAND_DISPLAY"

if [[ ! -f /sys/fs/cgroup/cgroup.controllers ]]; then
    die "cgroup v2 is not mounted at /sys/fs/cgroup. This script requires a kernel and userspace configured for unified cgroup v2."
fi

for controller in memory cpu; do
    if ! grep -qw "$controller" /sys/fs/cgroup/cgroup.controllers; then
        die "the '$controller' cgroup controller is not available on this system. Check your kernel configuration (CONFIG_MEMCG, CONFIG_CPU_CONTROLLER) and boot parameters."
    fi
done

controllers_to_enable=()
for controller in memory cpu; do
    if ! grep -qw "$controller" /sys/fs/cgroup/cgroup.subtree_control; then
        controllers_to_enable+=("$controller")
    fi
done

if ((${#controllers_to_enable[@]})); then
    enable_args=()
    for controller in "${controllers_to_enable[@]}"; do
        enable_args+=("+$controller")
    done

    if ! printf '%s ' "${enable_args[@]}" > /sys/fs/cgroup/cgroup.subtree_control; then
        die "could not enable cgroup controllers (${enable_args[*]}) in /sys/fs/cgroup/cgroup.subtree_control. This usually means the root cgroup still has processes in it, which prevents child controllers from being enabled. Move those processes into a child cgroup first."
    fi
fi

mkdir "$CGROUP_PATH"

cleanup_on_error() {
    rmdir "$CGROUP_PATH" 2>/dev/null || true
}
trap cleanup_on_error ERR

if ! printf '%s\n' "$RAM_BYTES" > "$CGROUP_PATH/memory.max"; then
    die "failed to write memory.max. The memory controller may be read-only or not delegated to this cgroup."
fi

if ! printf '%s\n' "$SWAP_BYTES" > "$CGROUP_PATH/memory.swap.max"; then
    die "failed to write memory.swap.max. Swap accounting may be disabled on this system; try running with a SWAP_LIMIT of 0 or check kernel swap settings."
fi

if ! printf '%s %s\n' "$CPU_QUOTA" "$CPU_PERIOD" > "$CGROUP_PATH/cpu.max"; then
    die "failed to write cpu.max. The cpu controller may be read-only or not delegated to this cgroup."
fi

echo "Cgroup limits:"
echo "  memory.max      = $(cat "$CGROUP_PATH/memory.max")"
echo "  memory.swap.max = $(cat "$CGROUP_PATH/memory.swap.max")"
echo "  cpu.max         = $(cat "$CGROUP_PATH/cpu.max")"

if ! echo "$$" > "$CGROUP_PATH/cgroup.procs"; then
    die "failed to move the current process into $CGROUP_PATH. The cgroup may not be writable by this shell."
fi
trap - ERR

[[ -n "${DISPLAY:-}" ]] && export DISPLAY
[[ -n "${WAYLAND_DISPLAY:-}" ]] && export WAYLAND_DISPLAY
[[ -n "${XAUTHORITY:-}" ]] && export XAUTHORITY

export HOME="$TARGET_HOME"
export USER="$TARGET_USER"
export LOGNAME="$TARGET_USER"
export XDG_RUNTIME_DIR="/run/user/$TARGET_UID"

if [[ -S "$XDG_RUNTIME_DIR/bus" ]]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
fi

exec setpriv \
    --reuid="$TARGET_UID" \
    --regid="$TARGET_GID" \
    --init-groups \
    -- bash -c 'exec "$@"' _ "${COMMAND[@]}"
