# Linux Performance Scripts for Gaming and Constrained Workstations

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/H7U02C6T2U)

A collection of small, dependency-light scripts for getting the
most out of a machine that would otherwise freeze, thrash, or
shut down under load. They were written for a laptop that
constantly bricked itself: running out of RAM, pinning both CPU
cores, and overheating when the fan stopped working. Each script
addresses one of those failure modes, and they are designed to
be used together.

All scripts are single files, require only standard Linux
userspace tools, and do not depend on any particular init
system. They work on OpenRC, systemd, runit, dinit, and anything
else that leaves the standard kernel interfaces available.

## Where to Put These Scripts

Place the scripts in `/usr/local/bin/` and make them executable:

    sudo cp script-name /usr/local/bin/
    sudo chmod +x /usr/local/bin/script-name

Files in `/usr/local/bin/` are on the default `PATH` for every
user on essentially every Linux distribution, so once a script
is there you can call it from any directory without a path
prefix:

    qqRunLimited 2G 1G 2 40 wine /path/to/application.exe

`/usr/local/bin/` is also the correct location from a packaging
perspective: it is reserved for locally installed software and
is not touched by the package manager, so your scripts survive
system updates. Do not place them in `/usr/bin/`, which is owned
by the distribution and will be overwritten on upgrade.

---

## qqRunLimited (cgroup-limiter)

Hard caps on RAM, swap, and CPU for any command.

`qqRunLimited` runs any command inside a Linux cgroup v2 with
three hard limits: physical RAM, swap, and aggregate CPU time.
It works with Wine, Flatpak, native binaries, AppImages, and
anything else you can launch from a shell, because it does not
care what the command is. It sets the limits, moves the process
into the cgroup, drops privileges to your user, and runs the
command. Everything the command spawns stays inside the limits.

### The Problem It Solves

On low-RAM systems, a runaway process can exhaust memory and
push the machine into thrashing before the kernel's OOM killer
reacts. The result is a freeze that requires a hard shutdown. On
systems with weak CPUs, a single process can pin every core and
make the desktop unresponsive. `qqRunLimited` gives you a hard
ceiling before that happens. If the process hits the memory
limit, the kernel kills it inside the cgroup rather than letting
it take down the system. If it hits the CPU quota, the
scheduler throttles it. The rest of the machine stays usable.

### What It Limits

- **Physical RAM** (`memory.max`) — maximum resident memory the
  process tree may use.
- **Swap / VRAM** (`memory.swap.max`) — maximum swap the process
  tree may use. Pass `0` to forbid swap entirely, which is useful
  when you want a hard physical-memory ceiling rather than
  letting the process spill into swap.
- **CPU time** (`cpu.max`) — an aggregate quota expressed as
  `cores × percent-per-core`. For example, `2 80` means two cores
  at 80% each, for a total of 160% of one core's CPU time. This
  is a throughput cap, not a core pin: the scheduler may still
  move the process between cores, but it cannot exceed the
  aggregate quota.

### Usage

    sudo qqRunLimited RAM_LIMIT SWAP_LIMIT CPU_CORES CPU_PERCENT_PER_CORE COMMAND [ARG...]

| Argument | Meaning |
| --- | --- |
| `RAM_LIMIT` | Physical memory cap. Bytes, or `K`/`M`/`G` suffix (`512M`, `2G`, `4096`). |
| `SWAP_LIMIT` | Swap cap, same format. Use `0` to forbid swap. |
| `CPU_CORES` | Number of CPU cores on the machine. |
| `CPU_PERCENT_PER_CORE` | Per-core CPU cap, 1 to 100. |
| `COMMAND [ARG...]` | The program to run and its arguments. |

### Examples

Limit a Wine game to 2G RAM, 1G swap, and 80% of two cores:

    sudo qqRunLimited 2G 1G 2 80 wine "Downloads/games/Dead Space 2/deadspace2.exe"

Limit a Flatpak app to 1.5G RAM, no swap, and 50% of one core:

    sudo qqRunLimited 1.5G 0 1 50 flatpak run com.example.App

Limit a native binary to 4G RAM, 4G swap, and 100% of four cores:

    sudo qqRunLimited 4G 4G 4 100 ./my-app

### Multiple Programs at Once

Each invocation gets its own cgroup, named after the command
being run (`memlimit-librewolf`, `memlimit-wine`, and so on),
with a numeric suffix if a cgroup with that name already exists
(`memlimit-librewolf-1`, `-2`, ...). This means you can run
several limited programs at the same time, each with its own
limits, without them colliding.

### How It Works

1. Validates arguments and converts memory values to bytes.
2. Checks that cgroup v2 is mounted and the `memory` and `cpu`
   controllers are available.
3. Enables the controllers in `cgroup.subtree_control` if they
   are not already enabled.
4. Creates a uniquely named cgroup under `/sys/fs/cgroup/` and
   writes `memory.max`, `memory.swap.max`, and `cpu.max`.
5. Moves its own shell into the cgroup while still root, so the
   unprivileged user never needs write access to the cgroup
   files.
6. Exports the session environment (`HOME`, `XDG_RUNTIME_DIR`,
   `DBUS_SESSION_BUS_ADDRESS`, `DISPLAY`, `WAYLAND_DISPLAY`,
   `XAUTHORITY`) so graphical apps can connect to the user's
   session.
7. Drops privileges to the user who invoked `sudo` and `exec`s
   the command.

Because cgroup membership is inherited, the command and
everything it spawns stay inside the limits. When the process
exits, the cgroup is empty and can be removed.

### Verifying and Tuning

The script prints the values it wrote to `memory.max`,
`memory.swap.max`, and `cpu.max` before launching, along with
the name of the cgroup it created. That is your first
confirmation the limits were applied.

Use `htop` to watch the command while it runs:

    htop

Press `Shift+M` to sort by memory, or `Shift+P` to sort by CPU.
If the command is killed by the memory limit, it disappears from
`htop`; the kernel's OOM killer acted inside the cgroup rather
than taking down the system.

You can also read the cgroup's current usage directly:

    cat /sys/fs/cgroup/memlimit-<name>/memory.current
    cat /sys/fs/cgroup/memlimit-<name>/cpu.stat

`memory.current` is the current resident memory of the cgroup.
`cpu.stat` shows how much CPU time the cgroup has consumed and
how often it was throttled.

Start with limits generous enough for the command to run, then
tighten them while watching `htop` and `memory.current`. If the
command is killed immediately, the memory limit is too low. If
the CPU quota makes the command stutter, raise
`CPU_PERCENT_PER_CORE`. The goal is the lowest limits that still
let the command function, so the rest of the machine stays
responsive.

### Requirements

- Linux with cgroup v2 mounted at `/sys/fs/cgroup`
- The `memory` and `cpu` cgroup controllers available
- `setpriv` (from util-linux)
- Root privileges (run with `sudo`)

---

## qqPowerfix

Portable battery and AC diagnostics.

`qqPowerfix` reports the state of a laptop's AC adapter and
battery, monitors plug/unplug events in real time, logs power
state to a CSV, and offers a soft recovery poke for machines
whose ACPI power drivers have stopped reporting correctly.

It works on any Linux system that exposes power supplies through
`/sys/class/power_supply`, which covers laptops from essentially
every vendor and desktops with a UPS or battery-backed device.
It does not assume node names like `AC`, `ACAD`, `BAT0`, or
`BAT1`; it classifies nodes by the kernel's standardized `type`
file (`Mains`, `UPS`, `Battery`). It handles both `energy_*`
(watt-hour) and `charge_*` (amp-hour) batteries, and it reports
every node it finds rather than overwriting when there are
several.

### Why It Exists

On some laptops, the ACPI power driver stops reporting the AC
adapter after a suspend/resume cycle or an embedded-controller
hiccup. The machine keeps running on battery even though it is
plugged in. `qqPowerfix` gives you a quick way to see whether
the driver is reporting, a soft way to prod it, and a documented
hard reset when the soft poke is not enough.

### Commands

| Command | What it does |
| --- | --- |
| `status` | One-shot summary of AC online state, battery status, capacity, energy, voltage, and cycle count. |
| `monitor` | Live line that updates once per second and prints an event line whenever AC state changes. |
| `log [file]` | Append a CSV row every 5 seconds for later analysis. Default file: `~/powerfix-<timestamp>.log`. |
| `fix` | Unbind/rebind the ACPI AC and battery drivers to poke the embedded controller, then re-report state and, if AC is still missing, print the hard EC reset procedure. Needs root. |
| `help` | Usage summary. |

### Usage

    qqPowerfix status
    qqPowerfix monitor
    qqPowerfix log
    qqPowerfix log /tmp/power.csv
    sudo qqPowerfix fix

### Requirements

A Linux system with `/sys/class/power_supply`. The `fix`
command needs root and uses `sudo` for the driver rebind. No
dependencies beyond a POSIX shell and coreutils.

---

## qqThermalManager

Adaptive thermal frequency control.

`qqThermalManager` learns which CPU frequencies are thermally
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

### What It Auto-Detects

- All online CPU cores (no hardcoded core list)
- The available frequency ladder from
  `scaling_available_frequencies`
- A CPU temperature sensor (`k10temp`, `coretemp`, `zenpower`,
  `cpu_thermal`, `soc_thermal`, or any readable hwmon temp
  input)
- A usable governor (`userspace`, `schedutil`, or `powersave`)

It refuses to run if it cannot find a temperature sensor, a
frequency ladder, or a governor, and explains what it looked
for. It never writes a frequency the hardware did not
advertise, and on exit it restores the full frequency range and
switches back to `schedutil` if available.

### Usage

    sudo qqThermalManager

Stop with `Ctrl+C`. The shutdown path prints the final scores for
every frequency and restores the dynamic range.

Logs go to `/var/log/thermal_manager/events.log` and
`/var/log/thermal_manager/scores.log`.

### Requirements

Linux with cpufreq sysfs, a readable hwmon temperature sensor,
and root (it writes `scaling_min_freq` and `scaling_max_freq`).
No dependencies beyond bash, awk, and coreutils.

---

## qqStressCpu2

CPU stress test for thermal characterization.

`qqStressCpu2` drives every online core to full load with a pure
busy loop, so that a thermal manager can observe how the machine
behaves at its highest sustained frequency. It is designed to be
run alongside `qqThermalManager`: start the manager first, then
start the stress test. The manager will step the frequency down
as the temperature rises, and the per-frequency scores it builds
during the stress run are what it uses afterward to choose a
safe operating point.

It auto-detects the core count with `nproc` and discovers a CPU
temperature sensor using the same hwmon search order as
`qqThermalManager`. Because both scripts read the same sensor,
the live temperature shown by `qqStressCpu2` is the same value
the manager is acting on.

The stress loop is a pure spin (`while :; do :; done`) with no
process spawning, so the load is steady and the measurement is
not polluted by fork overhead. `Ctrl+C` stops every worker
cleanly; the script kills only the PIDs it started and does not
touch the CPU governor, because the governor is owned by
`qqThermalManager` and is restored on its shutdown.

Output is a single live line: normalised load percentage from
`/proc/loadavg` divided by the core count, and the current CPU
temperature in degrees Celsius.

### Usage

    sudo qqStressCpu2

Stop with `Ctrl+C`.

### Requirements

bash, coreutils, `nproc`. Run with `sudo` so the environment
matches `qqThermalManager`. No dependencies beyond the kernel's
cpufreq and hwmon interfaces.

---

## qqMonitorTemps

Live CPU temperature and frequency readout.

`qqMonitorTemps` is the observation half of the thermal toolkit.
It reads the same hwmon temperature sensor and the same cpufreq
`scaling_cur_freq` files that `qqThermalManager` and
`qqStressCpu2` use, so the numbers on screen are the numbers the
manager is acting on. It does not control anything; it only
displays.

Run it during a `qqStressCpu2` session to watch the thermal
response of each frequency step. It shows the current
temperature (colour-coded at 75, 85, and 90 °C), the normalised
load from `/proc/loadavg`, and the current frequency of every
online core, not just `cpu0`. The per-core readout is what lets
you confirm that `qqCpuStateChange` actually pinned all cores
rather than one.

It auto-detects cores and the temperature sensor the same way
the other scripts do, and exits with an explanation if no sensor
is readable. No root is required to read.

### Usage

    qqMonitorTemps

Stop with `Ctrl+C`.

### Requirements

bash, awk, coreutils. cpufreq and hwmon sysfs.

---

## qqCpuStateChange

Lock the CPU to a known-safe frequency.

`qqCpuStateChange` is the enforcement half of the thermal
toolkit. After `qqThermalManager` has completed a stress test
and identified a frequency that stays thermally safe on this
machine, `qqCpuStateChange` pins every online core to that
frequency so the CPU cannot drift back to a higher clock that
overheats.

It reads `scaling_available_frequencies` from the kernel and
refuses to write a frequency the hardware did not advertise, so
it cannot be used to set an unsupported value. It applies the
target to every discovered core, prefers the `userspace`
governor (so `scaling_setspeed` works) and falls back to
`schedutil` or `powersave`.

### Usage

    sudo qqCpuStateChange 1700      # lock all cores to 1700 MHz
    sudo qqCpuStateChange --list    # show the frequency ladder
    sudo qqCpuStateChange --restore # return to dynamic range

`--restore` writes the advertised minimum and maximum back to
every core and switches to `schedutil` if available, which is
the same restoration path `qqThermalManager` uses on exit. Use
it when you no longer need the lock, or before running a new
stress test.

The script validates the requested frequency against the ladder
and lists the allowed values if the request is rejected. If the
CPU is idle and reports a lower current clock than the cap, it
tells you to check `scaling_max_freq` rather than assuming the
lock failed.

### Requirements

bash, coreutils, root. cpufreq sysfs.

---

## A Note on Fan Control

Fan control is deliberately not included in this collection as
a universal script. Unlike CPU frequency and temperature, which
the kernel exposes through standardized interfaces, laptop fan
control depends on the embedded controller register map of the
specific model. Writing to the wrong register can damage
hardware. If you need fan control, use a project that maintains
per-model configurations, such as NBFC-Linux, and verify that it
has a configuration for your exact machine before running it.

---

## Putting It Together

A typical session on a machine with marginal cooling looks like
this:

1. Start `qqThermalManager` in one terminal. It begins learning
   the thermal profile of the current frequency ladder.
2. Start `qqMonitorTemps` in a second terminal to watch the
   temperature and per-core frequency in real time.
3. Start `qqStressCpu2` in a third terminal. The load drives the
   temperature up; the manager steps the frequency down; the
   monitor shows both.
4. Let the stress run for a few minutes so the manager can score
   every frequency it reaches.
5. Stop the stress test and the monitor. The manager's exit
   output shows the final scores.
6. Use `qqCpuStateChange` to lock the CPU to the highest
   frequency that scored well, if you want the machine to stay
   at that frequency permanently.
7. Use `qqRunLimited` to launch individual heavy applications
   with RAM, swap, and CPU caps, so no single program can
   consume the whole machine.

## License

MIT. Use these scripts, modify them, post them, improve them.
