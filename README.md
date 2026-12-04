# Linux-Performance-Enhancing-Scripts-Gaming-Workstations
A collection of scripts that you can utilize to get the most out of your limited or superior hardware, I built these because my system would constantly brick due to running out of memory, or ram, or the cpu bottlenecking
# /local/usr/bin/ The Path of Convenience
I'm not certain if it's this way for all lniux users but scripts you place in here and grant permissions to with chmod +x so they can be executed as scripts...These scripts will be able to be called system wide in any directory, so assuming qqRunLimited is in /local/usr/bin/..."qqRunLimited 2G 1G 2 40 wine /path/to/application.exe" will work anywhere.
# qqRunLimited: cgroup-limiter: Hard Caps on RAM, Swap, and CPU for Any Command
cgroup-limiter is a small bash script that runs any command inside a Linux cgroup v2 with three hard limits: physical RAM, swap, and aggregate CPU time. It is designed for machines that lock up or freeze when a single process—a browser, a game, a compiler—consumes more resources than the system can survive.

It works with Wine, Flatpak, native binaries, AppImages, and anything else you can launch from a shell, because it doesn't care what the command is. It sets the limits, moves the process into the cgroup, drops privileges to your user, and runs the command. Everything the command spawns stays inside the limits.
The Problem It Solves

On low-RAM systems, a runaway process can exhaust memory and push the machine into thrashing before the kernel's OOM killer reacts. The result is a freeze that requires a hard shutdown. On systems with weak CPUs, a single process can pin every core and make the desktop unresponsive.

cgroup-limiter gives you a hard ceiling before that happens. If the process hits the memory limit, the kernel kills it inside the cgroup rather than letting it take down the system. If it hits the CPU quota, the scheduler throttles it. The rest of the machine stays usable.
What It Limits

Physical RAM (memory.max) — the maximum resident memory the process tree may use.

Swap / VRAM (memory.swap.max) — the maximum swap the process tree may use. Pass 0 to forbid swap entirely, which is useful when you want a hard physical-memory ceiling rather than letting the process spill into swap.

CPU time (cpu.max) — an aggregate quota expressed as cores × percent-per-core. For example, 2 80 means two cores at 80% each, for a total of 160% of one core's CPU time. This is a throughput cap, not a core pin: the scheduler may still move the process between cores, but it cannot exceed the aggregate quota.
Requirements

    Linux with cgroup v2 mounted at /sys/fs/cgroup

    The memory and cpu cgroup controllers available

    setpriv (from util-linux)

    Root privileges (run with sudo)

The script does not depend on any particular init system. It works on OpenRC, systemd, runit, dinit, and anything else that leaves cgroup v2 mounted and the controllers available.
Usage

sudo ./cgroup-limiter RAM_LIMIT SWAP_LIMIT CPU_CORES CPU_PERCENT_PER_CORE COMMAND [ARG...]

Arguments:

    RAM_LIMIT — physical memory cap. Accepts bytes or a K/M/G suffix (512M, 2G, 4096).

    SWAP_LIMIT — swap cap, same format. Use 0 to forbid swap.

    CPU_CORES — the number of CPU cores on the machine.

    CPU_PERCENT_PER_CORE — per-core CPU cap, 1 to 100.

    COMMAND [ARG...] — the program to run and its arguments.

Examples:

Limit a Wine game to 2G RAM, 1G swap, and 80% of two cores:

    sudo ./cgroup-limiter 2G 1G 2 80 wine "Downloads/games/Dead Space 2/deadspace2.exe"
    
Limit a Flatpak app to 1.5G RAM, no swap, and 50% of one core:

    sudo ./cgroup-limiter 1.5G 0 1 50 flatpak run com.example.App

Limit a native binary to 4G RAM, 4G swap, and 100% of four cores:

    sudo ./cgroup-limiter 4G 4G 4 100 ./my-app

How It Works

    Validates the arguments and converts memory values to bytes.

    Checks that cgroup v2 is mounted and the memory and cpu controllers are available.

    Enables the controllers in cgroup.subtree_control if they aren't already enabled.

    Creates /sys/fs/cgroup/memlimit and writes memory.max, memory.swap.max, and cpu.max.

    Moves its own shell into the cgroup while still root, so the unprivileged user never needs write access to the cgroup files.

    Exports the session environment (HOME, XDG_RUNTIME_DIR, DBUS_SESSION_BUS_ADDRESS, DISPLAY, WAYLAND_DISPLAY, XAUTHORITY) so graphical apps can connect to the user's session.

    Drops privileges to the user who invoked sudo and execs the command.

Because cgroup membership is inherited, the command and everything it spawns stay inside the limits. When the process exits, the cgroup is empty and can be removed.
Verifying That It Works

The script prints the values it wrote to memory.max, memory.swap.max, and cpu.max before launching the command. That is your first confirmation that the limits were applied.

To watch resource usage while the command runs, use htop:
text

htop

Press Shift+M to sort by memory, or Shift+P to sort by CPU. The processes inside the cgroup will show up as normal processes, and you can see whether the command is staying under the limits or being throttled. If the command is killed by the memory limit, htop will show the process disappearing; the kernel's OOM killer acted inside the cgroup rather than taking down the system.

You can also read the cgroup's current usage directly:
text

cat /sys/fs/cgroup/memlimit/memory.current
cat /sys/fs/cgroup/memlimit/cpu.stat

memory.current is the current resident memory of the cgroup. cpu.stat shows how much CPU time the cgroup has consumed and how often it was throttled.
Tuning the Limits

Start with limits that are generous enough for the command to run, then tighten them while watching htop and memory.current. If the command is killed immediately, the memory limit is too low. If the CPU quota is so low that the command stutters, raise CPU_PERCENT_PER_CORE. The goal is the lowest limits that still let the command function, so the rest of the machine stays responsive.
Notes

    The command runs as the user who invoked sudo, not as root.

    If setup fails before launch, the cgroup is removed automatically.

    A cgroup that is still in use by a running process is never removed; the script refuses to overwrite it.

    The script is a single bash file with no dependencies beyond the standard Linux userspace tools.

# qqPowerfix: portable battery and AC diagnostics for Linux

powerfix is a small shell script that reports the state of a
laptop's AC adapter and battery, monitors plug/unplug events in
real time, logs power state to a CSV, and offers a soft recovery
poke for machines whose ACPI power drivers have stopped reporting
correctly.

It works on any Linux system that exposes power supplies through
/sys/class/power_supply, which covers laptops from essentially
every vendor and desktops with a UPS or battery-backed device.
It does not assume node names like AC, ACAD, BAT0, or BAT1; it
classifies nodes by the kernel's standardized 'type' file (Mains,
UPS, Battery). It handles both energy_* (watt-hour) and charge_*
(amp-hour) batteries, and it reports every node it finds rather
than overwriting when there are several.

Commands:
  status    one-shot summary of AC online state, battery status,
            capacity, energy, voltage, and cycle count
  monitor   live line that updates once per second and prints an
            event line whenever AC state changes
  log       append a CSV row every 5 seconds for later analysis
  fix       unbind/rebind the ACPI ac and battery drivers to poke
            the embedded controller, then re-report state and, if
            AC is still missing, print the hard EC reset procedure

Why it exists: on some laptops, the ACPI power driver stops
reporting the AC adapter after a suspend/resume cycle or an EC
hiccup. The machine keeps running on battery even though it is
plugged in. powerfix gives you a quick way to see whether the
driver is reporting, a soft way to prod it, and a documented
hard reset when the soft poke is not enough.

Requirements: a Linux system with /sys/class/power_supply. The
'fix' command needs root and will use sudo for the driver
rebind. No dependencies beyond a POSIX shell and coreutils.

# qqThermalManager: adaptive thermal frequency control for Linux

qqThermalManager learns which CPU frequencies are thermally
safe for a given machine by scoring each frequency in the
kernel's advertised ladder against measured temperature over
time. Frequencies that stay cool gain score; frequencies that
push the temperature into the warm, danger, or critical zones
lose score. The manager then holds the CPU at the highest
frequency that has proven stable, stepping up when the machine
is cool and stepping down before the temperature reaches the
danger zone.

It was written for a laptop whose fan had stopped working. The
machine only overheated when it reached its maximum clock, so
capping frequency just below that point prevented the shutdown
without giving up all the performance. Because the scoring is
per-frequency and per-machine, the same logic works on any CPU
whose frequency ladder is exposed through cpufreq sysfs.

What it auto-detects:
  - all online CPU cores (no hardcoded core list)
  - the available frequency ladder from scaling_available_frequencies
  - a CPU temperature sensor (k10temp, coretemp, zenpower,
    cpu_thermal, soc_thermal, or any readable hwmon temp input)
  - a usable governor (userspace, schedutil, or powersave)

It refuses to run if it cannot find a temperature sensor, a
frequency ladder, or a governor, and explains what it looked
for. It never writes a frequency the hardware did not
advertise, and on exit it restores the full frequency range
and switches back to schedutil if available.

Requirements: Linux with cpufreq sysfs, a readable hwmon
temperature sensor, and root (it writes scaling_min_freq and
scaling_max_freq). No dependencies beyond bash, awk, and
coreutils. Logs to /var/log/thermal_manager/.

# qqStressCpu2: CPU stress test for thermal characterization

qqStressCpu2 drives every online core to full load with a
pure busy loop, so that a thermal manager can observe how the
machine behaves at its highest sustained frequency. It is
designed to be run alongside qqThermalManager: start the
manager first, then start the stress test. The manager will
step the frequency down as the temperature rises, and the
per-frequency scores it builds during the stress run are what
it uses afterward to choose a safe operating point.

It auto-detects the core count with nproc and discovers a CPU
temperature sensor using the same hwmon search order as
qqThermalManager (k10temp, coretemp, zenpower, cpu_thermal,
soc_thermal, then any readable temp input). Because both
scripts read the same sensor, the live temperature shown by
qqStressCpu2 is the same value the manager is acting on.

The stress loop is a pure spin (while :; do :; done) with no
process spawning, so the load is steady and the measurement
is not polluted by fork overhead. Ctrl+C stops every worker
cleanly; the script kills only the PIDs it started and does
not touch the CPU governor, because the governor is owned by
qqThermalManager and is restored on its shutdown.

Output is a single live line: normalised load percentage from
/proc/loadavg divided by the core count, and the current CPU
temperature in degrees Celsius.

Requirements: bash, coreutils, nproc. Run with sudo so the
environment matches qqThermalManager. No dependencies beyond
the kernel's cpufreq and hwmon interfaces

# qqMonitorTemps: live CPU temperature and frequency readout

qqMonitorTemps is the observation half of the thermal toolkit.
It reads the same hwmon temperature sensor and the same
cpufreq scaling_cur_freq files that qqThermalManager and
qqStressCpu2 use, so the numbers on screen are the numbers the
manager is acting on. It does not control anything; it only
displays.

Run it during a qqStressCpu2 session to watch the thermal
response of each frequency step. It shows the current
temperature (colour-coded at 75, 85, and 90 C), the normalised
load from /proc/loadavg, and the current frequency of every
online core, not just cpu0. The per-core readout is what lets
you confirm that qqCpuStateChange actually pinned all cores
rather than one.

It auto-detects cores and the temperature sensor the same way
the other scripts do, and exits with an explanation if no
sensor is readable. No root is required to read.

Requirements: bash, awk, coreutils. cpufreq and hwmon sysfs.

# qqCpuStateChange: lock the CPU to a known-safe frequency

qqCpuStateChange is the enforcement half of the thermal
toolkit. After qqThermalManager has completed a stress test
and identified a frequency that stays thermally safe on this
machine, qqCpuStateChange pins every online core to that
frequency so the CPU cannot drift back to a higher clock that
overheats.

It reads scaling_available_frequencies from the kernel and
refuses to write a frequency the hardware did not advertise,
so it cannot be used to set an unsupported value. It applies
the target to every discovered core, prefers the userspace
governor (so scaling_setspeed works) and falls back to
schedutil or powersave.

Usage:
  sudo ./qqCpuStateChange 1700      lock all cores to 1700 MHz
  sudo ./qqCpuStateChange --list    show the frequency ladder
  sudo ./qqCpuStateChange --restore return to dynamic range

--restore writes the advertised minimum and maximum back to
every core and switches to schedutil if available, which is the
same restoration path qqThermalManager uses on exit. Use it
when you no longer need the lock, or before running a new
stress test.

The script validates the requested frequency against the
ladder and lists the allowed values if the request is rejected.
If the CPU is idle and reports a lower current clock than the
cap, it tells you to check scaling_max_freq rather than
assuming the lock failed.

Requirements: bash, coreutils, root. cpufreq sysfs.

# License:
MIT. Use it, modify it, post it, improve it.
