# Handoff: dkinstaller 0.0.9-rc.8

State as of 2026-12-05. Branch `prerelease/0.0.9-rc.3`, tag `v0.0.9-rc.8` (rc.7 was `1ff21de`), pushed to
`github.com/BearzRobotics/dkinstaller`. No GitHub release object, only the tag. The ISO is built by a separate dkbuild
instance; nothing here builds one.

## What changed since rc.5

| Commit | Change |
|---|---|
| `ee98df7` | SELinux defaults to **enforcing** (AlmaLinux policy). The relabel is fail-safe: if `setfiles` fails or is missing, the installer sets `SELINUX=permissive` and touches `/.autorelabel`. |
| `4a5a714` | The installer no longer writes its own `/etc/issue`. (rc.8: it copies the live system's `/etc/dkinstaller/target-issue` to the installed `/etc/issue` when that file exists, else writes nothing.) |
| `0f4de42` | Users: one screen for root (two fields), one form per user (name, password, confirm, Administrator box). The first user is an administrator by default. Several users; only administrators go in `wheel`. Answers file: `[system] user_admin`, `[[users]]` (name, hash, admin). |
| `8156d11` | Tick lists (services, packages) keep their scroll position after a tick. |
| `01b9866` | SELinux: links the image's `selinux` service into `boot.d`; warns when the image has the policy but no service. |
| `bf6a80f` | dkconsole's `dktty1`..`dktty9` can replace the agetty `tty1`..`tty9`. Both on one console is a conflict (warning only, nothing is unticked). A `ttyN` is only switchable when the image has `dkttyN`. |
| `576e1cc` | Timezone picker: lists the image's zones, typing filters (`new york` finds `America/New_York`), scroll bar, Enter picks. Falls back to a text field when the image has no zoneinfo. |
| `1ff21de` | Version bump to rc.7. |

## Verified, and not

Verified: `zig build test` passes. An unattended UEFI install (SELinux enforcing, two users) ran in QEMU on
`dkde-devel-cli-20261204-2354.iso`. The installed disk had the right labels (`shadow_t`, `passwd_file_t`,
`login_exec_t`), `SELINUX=enforcing`, and no `.autorelabel`. A Debug build was driven in a pty with `--dry-run` through
the timezone picker at 80x24, 40x10 and 30x6 with no panic.

**Not verified:**
- **SELinux enforcing at boot.** The test ISO has no `selinux` service, so the installed system booted with SELinux
  *Disabled*. Needs an ISO with dinit-services r17/r18 and dkinitramfs r3 (the `50-selinux` post-mount hook). Check
  `getenforce` says `Enforcing` and `ausearch -m avc` is clean.
- The `boot.d/selinux` link step and the "no selinux service" warning have only unit tests.
- BIOS boot. The interactive UI's enforcing default (unit tests only).
- The `dktty*` service names are assumed, not seen on a real image. The tty conflict is shown on the services screen
  and the summary; only unit tests cover it.
- The timezone picker has not run on an ISO (it reads the image's own `/usr/share/zoneinfo`).

## Open issues

- **Root login hang.** One QEMU run had the root login on the serial console hang after the password (`tester` worked).
  A later install and boot from the same ISO (with its own older installer, not rc.6+) logged in as root fine, so
  I could not reproduce it. Cause unknown; SELinux being configured but not loaded is a guess. Retest on the new ISO.
- Nothing warns when a `ttyN` is unticked without a matching `dkttyN`, leaving that console with no login.
- `docs/live-greetd-leftovers.md` and `docs/bugs/08-live-greetd-leftovers.md` still describe the old `/etc/issue`
  behaviour.
- A test that the dkinitramfs step comes after the copy and packages and before the SELinux finish steps was proposed
  and not written. The plan order already satisfies it (copy, packages, services, initramfs, SELinux finish).
- Planned next, not started: essential vs recommended services, with "needed by X" derived from the dependency data
  (see the service-tier notes in the project memory).

## Working notes

- Build: Zig 0.17.1. Release build: `zig build -Dtarget=x86_64-linux-musl -Dcpu=x86_64 -Doptimize=ReleaseSafe --prefix OUT`.
  `[_]Key{.down} ** 25` does not compile; use the `downs(n)` helper in `src/ui/ui.zig`.
- The doc-sync test requires the toml block in `docs/AUTOINSTALL.md` to match `tests/auto/example.toml` exactly.
- QEMU harness: `tests/qemu/qemu_test.py` (pexpect). Live login is user `live`, then `sudo -s`. The test ISO may carry
  `dkrescue-install` at its root; the harness overlays it. Put VM disks on `/mnt/scratch` (the user asked), and delete
  them afterwards. The host is often under heavy load (load average 30 to 50), so installs and builds can take 30
  minutes or more.
- Release convention: version in `build.zig.zon` and `SPEC.md` line 3; commit "Version 0.0.9-rc.N: ..."; tag
  `v0.0.9-rc.N`. Never commit the Windows ISO in the repo root. Test ISOs are in `/mnt/dkbuild/out`.
- Do not `pkill` by pattern; it can hit the user's own VMs. Use `TaskStop` on background jobs instead.
