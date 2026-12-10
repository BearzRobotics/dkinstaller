# Handoff: dkinstaller 0.0.9-rc.17

State as of 2026-12-10. Branch `prerelease/0.0.9-rc.3`. Tag `v0.0.9-rc.17`. The ISO is built by a separate dkbuild
instance; nothing here builds one.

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

rc.14 and rc.15 have not been installed from an ISO. The other drives work (SPEC.md 5.3.5) has unit
tests only: install with a second disk, then boot with it unplugged (`nofail`). Try a blank drive and an NTFS partition
too.

## SELinux

The screens default to **enforcing** again (the user's call, 2026-12-08; in rc.14). dkbuild says (2026-12-08) that
`xdm_t` (the whole desktop session) and `local_login_t` are still permissive in the policy. It has queued permissive
fallback entries for GRUB and systemd-boot. Only dklilo gets the "(SELinux permissive)" entry.

## Next

1. dkbuild makes an ISO with rc.16.
2. Still to check: encrypted and ZFS roots on UEFI and real hardware; an encrypted install under enforcing; the keymap
   at the unlock prompt with a non-US layout; the final screen's shell on an encrypted or ZFS root; the "(text login)"
   and splash entries; red conflicts on the services screen; the DNS screen at 80x24.

## What the installer looks for in an image (dkbuild's side)

An option that is missing on the screens usually means one of these is not in the image.

| Feature | Needs |
|---|---|
| Encrypted root | `pre-mount.d/30-luks` (cryptsetup-initramfs), `cryptsetup`, `dkinitramfs` |
| Unattended encryption | the above, and `age` on the live system |
| ZFS root | `pre-mount.d/40-zfs` (zfs-initramfs), `zpool`, `extra/zfs.ko` for the kernel, `dkinitramfs`, the `zfs` service |
| Text login question | `/etc/dinit.d/text-boot` (dinit-services r23), and greetd or sddm |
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

- Unticking `elogind` does nothing while `greetd` is on: the image's greetd `depends-on: elogind`.
- The install log is copied after the labelling, so that one file has no label.
- Nothing warns when a `ttyN` is unticked without a matching `dkttyN`.
- Root login hang on the serial console, seen once on rc.6-era testing, not reproduced.
- `docs/live-greetd-leftovers.md` and `docs/bugs/08-live-greetd-leftovers.md` still describe the old `/etc/issue`.
- Not written: a test that dkinitramfs runs after the copy and packages and before the SELinux finish steps.
- Planned, not started: essential vs recommended services, with "needed by X" from the dependency data.
- Seen on the test machine with older packages, not looked into since: `firewall-cmd --state` said `failed`
  (a python-nftables error). A packaging matter if it is still there.
- The user mentioned having asked for a DNS table "in that entry"; what was meant is not known, ask.

## Working notes

- Build: Zig 0.17.1. Release build: `zig build -Dtarget=x86_64-linux-musl -Dcpu=x86_64 -Doptimize=ReleaseSafe --prefix OUT`.
  `[_]Key{.down} ** 25` does not compile; use the `downs(n)` helper in `src/ui/ui.zig`.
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
