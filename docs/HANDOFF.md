# Handoff: dkinstaller 0.0.9-rc.12

State as of 2026-12-07. Branch `prerelease/0.0.9-rc.3`, tag `v0.0.9-rc.12`. The ISO is built by a separate dkbuild
instance; nothing here builds one.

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

`zig build test` passes. **Nothing since rc.8 has been checked on an ISO here.** dkbuild booted both unlock hooks in a
VM with its own minimal roots, not through dklilo. The services screen with a `services.d` drop-in present has no
test.

## SELinux

dkbuild reports (2026-12-07) that an enforcing boot of the test machine reached the desktop with
selinux-policy-targeted r6, with `xdm_t` and `local_login_t` permissive. The screens still default to permissive:
make enforcing the default again once a fresh install boots and logs in under it (the user's call).

## Next

1. dkbuild makes an ISO with rc.12. Check, in QEMU on UEFI and BIOS or on
   the test machine:
   - Encrypted install: boots through dklilo and unlocks, with a non-US keymap too.
   - Unattended encrypted install, answers file on a USB stick: the .age file is on the stick and on /boot, decrypts,
     and its passphrase unlocks the disk.
   - ZFS install: boots; `/home` is mounted; `rootfscheck` and `rootrw` cope; no new SELinux denials in permissive.
   - The final screen's shell reopens an encrypted or ZFS root.
   - An ext4 install ends without ZFS, and that step gives no warning.
   - The splash and the "(text login)" entries.
   - Services screen: conflicts are red and readable; unticking `selinux` preselects "disabled".
   - The installed `/etc/apk/repositories` is the image's target repository; the dksysconf step has no warning.
   - An enforcing install boots and logs in. "(SELinux permissive)" is the way back.
2. If enforcing works, ask whether to make it the screens' default again (`src/ui/ui.zig`, `Draft.selinux`).

## Test machine

A LAN machine the user said may be broken by testing; ask for its address and login. Left by this work, all of it
gone after a fresh install: a hand-loaded SELinux module `dk_initramfs`, a hand-written `file_contexts.local`
(delete the file; `semanage` does not know it), a static IP, extra dklilo entries, and backups in `/root`. dkconsole
had an unreleased build on it for the user to check: ask before wiping it.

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
- The doc-sync test requires the toml block in `docs/AUTOINSTALL.md` to match `tests/auto/example.toml` exactly.
- QEMU harness: `tests/qemu/qemu_test.py` (pexpect). Live login is user `live`, then `sudo -s`. The test ISO may carry
  `dkrescue-install` at its root; the harness overlays it. Put VM disks on `/mnt/scratch` (the user asked), and delete
  them afterwards. The host is often under heavy load, so installs and builds can take 30 minutes or more.
- Release convention: version in `build.zig.zon` and `SPEC.md` line 3; commit "Version 0.0.9-rc.N: ..."; tag
  `v0.0.9-rc.N`. Never commit the Windows ISO in the repo root. Test ISOs are in `/mnt/dkbuild/out`.
- Do not `pkill` by pattern; it can hit the user's own VMs. Use `TaskStop` on background jobs instead.
