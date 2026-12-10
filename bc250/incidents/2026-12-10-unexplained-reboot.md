# Incident: unexplained reboot while unattended (2026-12-10 05:13Z)

## What happened

The board rebooted at **05:13** - about 42 minutes after the 04:31 boot that ran normal
Linux with amdgpu. Nobody was logged in and no work queue item requires a reboot, so the
reset was not intended. Damage: none. The board came back on the **safe default entry**
(`module_blacklist=amdgpu`), which is exactly what that configuration is for.

## What it invalidates

1. **The Linux-side watchdog did not persist.** `/root/bc250-tools/wd.sh` was started on
   an earlier boot with `setsid nohup`; after the 04:31 reboot it was simply gone - no
   process, `/dev/watchdog` absent because `sp5100_tco` is not auto-loaded. So between
   04:31 and 05:13 the board had **no** watchdog at all, despite my having recorded it as
   `active`. A keepalive started by hand does not survive a reboot and nothing restarts
   it.

2. **My `RuntimeWatchdogUSec=60s` change is the most plausible self-inflicted cause.**
   I added it to `/etc/systemd/system.conf` and ran `daemon-reexec`; at the time
   `systemctl show` reported 0, but systemd re-reads that setting at startup, so the
   04:31 boot may well have armed it. If a ping was ever missed, systemd resets the box.
   That is the shape of this event. **Removed** (verified `RuntimeWatchdogUSec=0` and the
   line is gone from `system.conf`).

3. **`pgrep -cf wd.sh` returning 3 was a false positive** - it matched the ssh command
   line carrying the string. Use `ps -eo pid,cmd | grep wd.sh | grep -v grep`.

## What could not be determined

`journalctl --list-boots` shows only the current boot, so the previous boot's log was not
persisted and the cause cannot be confirmed. Recorded as unresolved rather than guessed.

## Rules going forward

- Do **not** arm a keepalive for unattended work. It cannot be relied on to survive, and
  a watchdog that resets the box while nobody is looking is worse than none.
- Arm it at the *start* of a supervised cycle and confirm `state=active` then.
- Do not put watchdog policy in `system.conf` and assume it took effect; verify after a
  *boot*, not after `daemon-reexec`.
