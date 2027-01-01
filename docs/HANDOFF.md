# Handoff: dkinstaller 0.0.9-rc.25

State as of 2027-01-01. Tag `v0.0.9-rc.25` (a GitHub pre-release, no files), made on `main`, which since the merge on
2026-12-25 has every change from rc.1 on (the old rc line is `prerelease/0.0.9-rc.21`). The ISO is built by a
separate dkbuild instance; nothing here builds one.

## What changed in rc.25

- `fstab` (SPEC.md 5.6.4): the pseudo-filesystem lines mount `/dev` before `/dev/pts`; `/dev/pts` came first, and
  `findmnt --verify` reported "wrong order: /dev/pts specified before /dev" on installed systems. A test checks that
  no mount point comes before the one it is under. FenrirOS's base-files and live fstab had the same order (fixed in
  dkbuild).

## What changed in rc.24

- Two kernels in one image (SPEC.md, ZFS): FenrirOS's ZFS images carry `linux` (the newest) and `linux-zfs` (the newest
  series OpenZFS supports) and boot `linux-zfs`. The probe reads each kernel package's kernel-keep manifest
  (`/usr/lib/kernel-keep/<package>.manifest`: its `vmlinuz-*` and module directory, and whether `extra/zfs.ko` is there).
  A system that keeps ZFS boots the newest kernel with the module and removes the kernel packages without it; any other
  boots the newest kernel, and removing `zfs` takes `linux-zfs` (only `zfs` depends on it). dkinitramfs gets the chosen
  kernel's `--release`. ZFS is offered when any kernel of the image has the module. Not tried on a machine yet.

## What changed in rc.23

- The seat (SPEC.md 5.8, "The seat"): `seatd` and `elogind` both ticked is a conflict on the services screen and the plan
  refuses it; greetd or sddm with neither is a warning. The one that is on is written to `/etc/dksysconf/seat`, and
  `seat-select apply` (dksysconf's `seat-choice`, when the image has it) runs in the new system so greetd's PAM file matches.
  A laptop ran both: the greetd package said `depends-on: seatd` while the image enabled elogind; greetd r6 (dkbuild) starts
  after either and starts neither.

## What changed in rc.22

- Tests and docs only; the installer is the same as rc.21. The QEMU config test (`tests/qemu/config_test.py`) now
  follows the image's network stack (a `dhcpcd.conf` check next to the NetworkManager one) and reads the last line of
  a command's output without the live shell's escape codes. The handoff lost its stale notes.

## What changed in rc.21

- Guided network setup (SPEC.md 5.9) lists every interface found, each with its current setting, and configures only
  the one picked: DHCP, static, disabled, or back to the default (a wired interface), or the WiFi network (a wireless
  one). DNS servers and the search domain are one entry in the same list; **Done** keeps everything. Coming back to the
  screen shows the earlier choices. Interfaces that are not picked get no setting. This replaces the old walk through
  every wired interface. The user reported that settings did not stick; that was not reproduced, and the likely cause is
  the old screen rebuilding its state on every pass. If settings still vanish on an installed system, look at the
  image's network service, not the installer's files.
- Unit tests: 185 pass (`-Dtarget=x86_64-linux-musl`, see Working notes). A new test drives the hub.
- Checked in QEMU (BIOS, `server.iso`, a quick server install image that uses dhcpcd): the installer's block in
  `/etc/dhcpcd.conf` is right (`interface`, `static ip_address`, `static routers`, `static domain_name_servers`,
  `static domain_search`), and the installed system boots. The new screen itself was **not** driven in QEMU, and the
  NetworkManager keyfile output was not tried (the image has no NetworkManager).

## What changed in rc.18 to rc.20

From the commit subjects; not re-read in detail.

- rc.18: new users get `dksh` as their login shell; plain `dksysconf` output.
- rc.19: documentation audit (full `--help`, autoinstall gates, answers keys, troubleshooting). No functional change.
- After rc.19: the Packages screen offers the package sets published next to the live system's repository
  (`packages-sets.txt`, over curl or wget) for online installs.
- rc.20: services live in `/usr/lib/dinit.d` (selinux, filesystems, text-boot); every text console `tty1`..`tty12` and
  `dktty1`..`dktty12` is a choice. `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md` and `ai/` (the documentation standard) were added.

## What changed in rc.17

- XFS and ZFS roots work with dklilo through a separate ext4 `/boot`; ZFS no longer needs the whole disk.
- NTFS partitions are checked, read only, while probing. One that is smaller than its filesystem stops the install
  unless it is being erased. This follows a real install where cfdisk's Resize cut Windows short.
- "Shrink Windows to make room" (SPEC.md 5.3.9). UEFI and GPT only; the ISO needs `ntfsresize` and `ntfs-3g.probe`.
- **None of this has been installed or booted**, in a VM or on hardware, and the new screens have not been driven.
  `ntfsresize` and `sfdisk` were tried only on scratch image files. Test the shrink on a VM with a real Windows
  install, then boot Windows and check the files.

## What changed in rc.16

- A freshly formatted data drive is given to the first user.
- Snapshot layout for btrfs and ZFS (SPEC.md 5.3.7); the `snapshot` tool is dkbuild's and not written. dkbuild also has to
  order the `zfs` service before anything that logs to `/var/log`. Never booted.
- Cleanup (SPEC.md 5.3.8). The removal script was run with the image's apk on a copy of its package database (scripts
  off): the right packages go. Not run in a real install.

## What changed in rc.15

- Other drives: a drive with no partitions can be used whole, and NTFS partitions can be mounted (kept only).

## What changed in rc.14

- Other drives can be given mount points with every layout, with default options.
- Fixed with it: Windows on a drive formatted for a mount point is protected in every layout.
- SELinux defaults to enforcing; public DNS servers are listed under the DNS field.

## What changed in rc.13

- Fixed: `dkinitramfs` and `dksysconf` were looked for in `/usr/bin`; they are in `/usr/sbin`. So every encrypted and ZFS
  install was refused, ordinary installs kept the image's prebuilt initramfs (rc.4 to rc.12), and `dksysconf` never ran
  (rc.10 to rc.12). **Both steps run on an install for the first time from this release.**
- Fixed: SELinux labelling stopped at the root filesystem; separate partitions and the ZFS `/home` are now named.

## What changed since rc.11

- Unattended encryption: `[install] encrypt_public_key` (docs/AUTOINSTALL.md). The ISO needs `age`. dkbuild checked the
  `age -a -r KEY` command; the installer has never run it, and the save beside the answers file is untested.
- AUTOINSTALL.md no longer says ZFS is refused.

## What changed since rc.10

- Encrypted root and ZFS root (SPEC.md 5.3): whole disk and dklilo only.
- ZFS packages are removed from a system with no use for ZFS.
- Boot entries: `splash` when plymouth is installed; an optional "(text login)" entry.
- Fixed: with a separate `/boot`, dklilo.conf named the microcode as `/boot/microcode.img`, a path that is not there.
- `text-boot` is not listed as a service.

## Verified, and not

dkbuild reports (2026-12-08, ISO dkde-devel-20261208-0549, rc.13): ZFS, public-key encrypted and plain ext4 installs
boot with no workarounds; `restorecon -n` finds nothing wrong in `/boot`, `/home` or `/etc`; `dksysconf check` is clean;
a desktop login on ZFS under enforcing works; standard installs pass. **Not checked:** UEFI or real hardware for
encrypted or ZFS roots, an encrypted install under enforcing. The services screen with a `services.d` drop-in present
has no test.

None of rc.14 to rc.20 has been installed from an ISO (the user, 2026-12-25). The other drives work (SPEC.md 5.3.5) has unit
tests only: install with a second disk, then boot with it unplugged (`nofail`). Try a blank drive and an NTFS partition
too.

## SELinux

The screens default to **enforcing** again (the user's call, 2026-12-08; in rc.14). dkbuild says (2026-12-08) that
`xdm_t` (the whole desktop session) and `local_login_t` are still permissive in the policy. It has queued permissive
fallback entries for GRUB and systemd-boot. Only dklilo gets the "(SELinux permissive)" entry.

## Next

1. dkbuild makes an ISO with rc.24, with linux and linux-zfs; install once with a ZFS root and once with ext4, and check
   which kernel each boots (`uname -r`) and that the other kernel package is gone.
2. The user has updated their laptop with it and it is running (2026-12-25; which release was not said, and that is
   not an install from an ISO). Drive the new network screen in a VM, on an image with NetworkManager and on one with
   dhcpcd, and reboot to see the settings hold.
3. Still to check: encrypted and ZFS roots on UEFI and real hardware; an encrypted install under enforcing; the keymap
   at the unlock prompt with a non-US layout; the final screen's shell on an encrypted or ZFS root; the "(text login)"
   and splash entries; red conflicts on the services screen; the DNS screen at 80x24.

## What the installer looks for in an image (dkbuild's side)

An option that is missing on the screens usually means one of these is not in the image.

| Feature | Needs |
|---|---|
| Encrypted root | `pre-mount.d/30-luks` (cryptsetup-initramfs), `cryptsetup`, `dkinitramfs` |
| Unattended encryption | the above, and `age` on the live system |
| ZFS root | `pre-mount.d/40-zfs` (zfs-initramfs), `zpool`, `extra/zfs.ko` for the kernel, `dkinitramfs`, the `zfs` service |
| Text login question | `text-boot` in `/usr/lib/dinit.d` or `/etc/dinit.d` (dinit-services r23), and greetd or sddm |
| Splash | `/usr/sbin/plymouthd` in the new system |

The hooks are under `/usr/lib/dkinitramfs/hooks/`. On an install without ZFS, check that `zfs-kmod` really goes when
`zfs` and `zfs-initramfs` are removed: it holds kernel upgrades back.

## Not supported yet

Encryption or ZFS with free space, existing partitions, GRUB or systemd-boot; encryption of a ZFS root; unlocking at
boot without typing (TPM or key file).

## Test machine

A LAN machine the user said may be broken by testing; ask for its address and login. Its SSH host key had changed on
the evening of 2026-12-07, which fits a fresh install but was not confirmed with the user. If it was **not**
reinstalled, it still has this work's leftovers: a hand-loaded SELinux module `dk_initramfs`, a hand-written
`file_contexts.local` (delete the file; `semanage` does not know it), a static IP, extra dklilo entries, and backups
in `/root`.

## Open issues

- Unticking `elogind` did nothing while `greetd` was on (the image's greetd `depends-on: elogind`; the package's said
  `depends-on: seatd`, which started seatd beside elogind). Fixed in greetd r6 and `dkbuild image` (2026-12-25): greetd starts
  after either and starts neither, so the seat is what the services list says. Older images still have the dependency.
- The install log is copied after the labelling, so that one file has no label.
- Nothing warns when a `ttyN` is unticked without a matching `dkttyN`.
- Root login hang on the serial console, seen once on rc.6-era testing, not reproduced.
- `docs/live-greetd-leftovers.md` (a 2026-11-25 note from reading the code, never tested) has an update banner for
  `/etc/issue` only; the rest is as it was written.
- Not written: a test that dkinitramfs runs after the copy and packages and before the SELinux finish steps.
- Planned, not started: essential vs recommended services, with "needed by X" from the dependency data.
- Seen on the test machine with older packages, not looked into since: `firewall-cmd --state` said `failed`
  (a python-nftables error). A packaging matter if it is still there.

## QEMU config test (tests/qemu/config_test.py)

Run as `LIVE_USER=live python3 tests/qemu/config_test.py --iso ISO --binary zig-out/bin/dkrescue-install --firmware bios`
(needs `pexpect`; there was no OVMF on this host, so only BIOS ran). The network checks follow the image's stack:
the NetworkManager keyfile, or the installer's block in `dhcpcd.conf`. The answers still assume a desktop image: with
`server.iso` (a quick server install image, 2026-12-24, dhcpcd) the services check fails by design (`greetd`,
`bluetoothd`), and the install is refused at "no such service in the image: greetd" unless the answers drop them. With
those two lines dropped everything else passed on 2026-12-25 (the NetworkManager path was not exercised). Two fixes to
the test itself came out of it: the bash live shell ends output with a bracketed-paste
escape (`ESC[?2004h`), which made the "live user removed" and "bind mounts cleaned up" checks read the wrong line
(`last_line()` strips it).

## Working notes

- Build: Zig 0.17.1. Release build: `zig build -Dtarget=x86_64-linux-musl -Dcpu=x86_64 -Doptimize=ReleaseSafe --prefix OUT`.
  `[_]Key{.down} ** 25` does not compile; use the `downs(n)` helper in `src/ui/ui.zig`.
- On this host plain `zig build test` fails at compile with only a "StaticElfFile" warning, on a clean tree too; use
  `zig build test -Dtarget=x86_64-linux-musl`.
- `zig build test` does not compile `src/main.zig`: run the release build before tagging. Some tests flush to disk, so
  on a busy machine a run has taken 25 minutes while doing nothing; check the load before calling it stuck.
- The doc-sync test requires the toml block in `docs/AUTOINSTALL.md` to match `tests/auto/example.toml` exactly.
- QEMU harness: `tests/qemu/qemu_test.py` (pexpect). Live login is user `live`, then `sudo -s`. The test ISO may carry
  `dkrescue-install` at its root; the harness overlays it. Put VM disks on `/mnt/scratch` (the user asked), and delete
  them afterwards. The host is often under heavy load, so installs and builds can take 30 minutes or more.
- Release convention: version in `build.zig.zon` and `SPEC.md` line 3; commit "Version 0.0.9-rc.N: ..."; tag
  `v0.0.9-rc.N`; push both; a GitHub pre-release (`gh release create --prerelease --latest=false`, no files);
  send dkbuild the tag archive's URL and sha256. Releasing needs the user's OK. Never commit the Windows ISO in the repo root. Test ISOs are in `/mnt/dkbuild/out`.
- Do not `pkill` by pattern; it can hit the user's own VMs. Use `TaskStop` on background jobs instead.
