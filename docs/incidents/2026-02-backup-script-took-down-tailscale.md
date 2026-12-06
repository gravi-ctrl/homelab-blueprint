# Testing my backup script over SSH took down Docker and Tailscale, locking me out of my own server

**Date:** 2026-02  
**Severity:** high (all services down for about a week with no remote way to recover; an HDD failure followed shortly after)  
**Status:** resolved

## Summary
While about a week away from home, I edited my server backup script over SSH from my phone and ran it to test the change. The script stops Docker for a consistent backup, which also stops the Tailscale container my SSH session depended on. I lost access, Docker stayed down, and I could only fix it by physically logging in when I got home. The server came back, and shortly afterwards the data HDD failed. I restored from the backups the script had made.

## Impact
- All Docker services (Nextcloud, Tailscale, everything under `/opt/stacks`) were down for roughly a week.
- That backup run never completed, so the archive from it was unusable, a partial `.tar.zst` left behind.
- After the HDD failure, everything the script backed up was restored. Anything outside its scope was lost. This includes any media I had downloaded, romm's games, server's version of the syncthing dir.

## Timeline
- **Long before (separate incident):** I had no backups and no automation, just crontabs and a good container stack. A first failure took everything. I ended up booting an old laptop next to a friend, just to photograph my crontabs with my phone camera. That is what made me build the scripts and automation I run today.
- **After that:** I wrote `local-opt-backup.sh` and ran it weekly from root's crontab at 5:30am on Mondays (it is Thursday now). The first version used `tar -cJ` (xz) with almost no excludes and waited 300 seconds for the disk after restarting everything. A later one switched to zstd with a long exclude list and a 60 second wait. The script's git history starts on 2026-02-02, and for the following weeks changes were committed automatically by `git-auto-sync.py` with timestamp-only messages, so the history says when the file changed but not what changed. I can't tell from that history which version was live that day. It doesn't change the analysis: both versions had only the `EXIT` trap and both stopped Docker the same way.
- **Feb, away from home for about a week:** I made a code change to the script over SSH from Termux and ran it to see if it worked. This was before PRs, shellcheck, or any test setup, so testing on the live server was how I did it.
- **Moments later:** the script masked and stopped `docker.socket`, `docker.service` and `containerd`. The Tailscale container went down with them and my SSH session was kicked. I realised straight away what I had done.
- **Hypotheses:** none, because there was nothing to try. No second VPN, no port forward, nobody at home to help.
- **Turning point:** when I got home I logged in at the machine and found Docker still stopped, with `docker.socket` still masked.
- **Fix:** removed the mask, started Docker and brought the containers back up.
- **Shortly after:** the server kept running but barely. Then the HDD failed.
- **Recovery:** restored from the backup. Almost everything the script covered came back.

## Root cause
I ran an untested edit of a script that deliberately stops Docker, on the production server, from a session whose only way in was a container that script stops.

The thing that made it a trap: I had moved Tailscale from the host into a container for the sake of containerisation, and forgot that the move made it part of what the backup takes down. The symptom I saw was "SSH kicked me out". The cause was that my access path and the thing being stopped were the same thing, and I had no separate place to test changes.

Two weaknesses made a short outage long:
- The only safety net was an `EXIT` trap, and the mask was persistent (`systemctl mask`), so Docker would have stayed blocked even across a reboot. The trap was supposed to unmask and restart Docker, but the mask was still in place when I got home, which suggests it never ran.
- No second way in, and nothing that would bring Docker back on its own.

## What made it hard
- Nothing warned me. The session just died.
- I was a week away with no out-of-band access, so a five-minute mistake became a week-long outage.
- The HDD failure right afterwards made it hard to tell what had caused what.
- Both script versions waited for "HDD I/O to settle" after restarting all stacks (300 seconds in the first, 60 in the later one), so the disk was already slow under load. The first version also archived everything under `/opt/stacks` with xz at low thread count, so each run read far more data and kept Docker down for longer. The server had a single HDD, so the backup was reading `/opt/stacks` and writing the archive on the same disk at the same time.
- **Open question:** the trap should have restarted Docker, so why didn't it? Likely explanations: the process was killed in a way that skips traps (for example SIGKILL when the session was torn down), or it was stopped before the trap could finish. I haven't reproduced it. The current version no longer depends on the answer: it traps `HUP` explicitly and detaches itself when started from a terminal.

## Resolution
- Immediate: logged in locally, `systemctl unmask docker.socket`, started Docker, brought the stacks back up.
- The script was reworked in stages over the following months (the latest piece, extra corruption checks, landed in PR #121 in Nov 2026). Compared with the Feb version, the current one:
  - **Detaches itself when started by hand.** If it sees a terminal, it relaunches itself as a transient `systemd-run` unit and tells me it is safe to disconnect, so a dropped SSH session can't interrupt it. This closes the exact hole I fell into.
  - **Cleans up on every exit path.** An `EXIT` cleanup, with `INT`, `TERM` and `HUP` traps routed into it, restores Docker and then restarts only the stacks that were running before.
  - **Uses a runtime-only mask** (`systemctl mask --runtime`), so even a reboot clears it. The Feb version used a persistent mask, which would have survived a reboot.
  - **Bounds the downtime:** a 60 minute timeout on the archive step, and a Telegram warning five minutes before a scheduled run. The manual unit also gets `TimeoutStopSec=15min`, so a manual `systemctl stop` can't be SIGKILLed halfway through cleanup.
  - **Shuts down gracefully:** snapshots the running stacks, then runs `docker compose down` on each instead of pulling the daemon out from under them.
  - Takes a lock so two runs can't overlap, and refuses to run without root.
  - **Verifies the archive** before deleting anything old: it is age-encrypted `tar.zst`, decrypted and tested with `zstd -t`, and checked for every expected path. The two newest are kept locally.
  - **Copies offsite:** after verification the archive is uploaded to Backblaze B2 with rclone and pruned (30 days, never fewer than 3 copies), with Telegram alerts if the upload or prune fails. Syncthing still carries the local archive to my PC and phone.
  - **Checks health properly:** only looks at the stacks it restarted, catches containers that flap, and sends a Telegram alert.
  - **Recovers after a crash, power loss, hang or hard kill.** A companion script, `local-opt-backup-recover.sh`, brings back the stacks recorded in the snapshot, and starts Docker first if it is still down. It runs in two ways. From root's crontab at `@reboot` (wrapped in `cron-guard`), after a crash or power loss, where the runtime mask disappears with the reboot. And from a transient systemd timer (`docker-backup-rescue`, 120 minutes) that the backup arms before it stops anything and disarms once everything is back up, a dead man's switch for a backup that hangs or is SIGKILLed, where traps can't run. Recovery matters because the backup takes stacks down with `docker compose down`, which removes their containers, so they would not restart by themselves.
- An intermediate version used an `at` job as a dead man's switch (restart Docker after 60 minutes). The systemd detachment and cleanup design replaced it, and the rescue timer above is its systemd-based successor.
- Moved Tailscale out of Docker. It now runs on the host, with the node state copied over so it kept its IP, name and subnet route, so SSH and LAN access no longer depend on Docker at all. IP forwarding is set through sysctl.d so subnet routing doesn't depend on Docker either.
- Remaining limitation: the rescue timer restores Docker and the stacks but does not stop a hung backup, so if a stuck process wakes up much later it could take Docker down again. Rare, and not handled.
- Verification: I tested the final design: started it from SSH and dropped the session, and killed it with `kill -9` mid-backup to watch the rescue timer bring Docker back].

## What went well / what didn't
**Went well**
- Every archive lands in a Syncthing folder that syncs to my PC and phone, so when the HDD failed there was a copy off the failed disk and the restore worked. Backups are now also uploaded to Backblaze B2. It was not a repeat of the first incident.
- The incident kept pushing the script toward real failure handling, and over the following months it got it.

**Didn't**
- I treated a script that takes down infrastructure as safe to run from anywhere.
- I edited and tested on the live server.
- I forgot a dependency (Tailscale in a container) after changing the architecture.
- Retention kept one unverified copy, and the backup scope did not cover everything I cared about.
- The server had one HDD, and the backup was read from and written to that same disk. Only the Syncthing copies on my PC and phone made it a real backup.

## Follow-ups
- [x] Cleanup on every exit path (`EXIT`, `INT`, `TERM`, `HUP`) that restarts only the stacks that were running
- [x] Manual runs detach into a systemd unit, so an SSH drop can't interrupt them
- [x] Runtime-only mask (a reboot clears it) and a 60 minute timeout on the archive step
- [x] `@reboot` recovery script that restarts the stacks after a crash or power loss mid-backup
- [x] Verify the archive before pruning old backups
- [x] Uptime Kuma heartbeat during the run
- [x] PRs and shellcheck before changes reach the server
- [ ] Reproduce the Feb failure in a VM to learn why the trap did not fire
- [x] Rescue timer so a hung or hard-killed backup still gets Docker and the stacks back, plus a longer `TimeoutStopSec` on the manual unit so a manual stop can't be SIGKILLed mid-cleanup
- [x] Tailscale on the host (or a second independent access path), so remote access does not depend on Docker
- [ ] SMART monitoring and alerts on the data disk
- [x] Periodic restore test of the archive
- [ ] Move the server's data and Docker volumes to an SSD
- [x] Keep copies of the backup off the machine (Syncthing to my PC and phone, plus Backblaze B2)

## Lessons
Before running anything that can cut off your own access, make sure you have a way back in that does not depend on it. And test changes somewhere that is not the production server. A backup only counts if a copy lives somewhere other than the disk it protects.
