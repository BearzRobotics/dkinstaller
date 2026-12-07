# Handoff: dkinstaller 0.0.9-rc.9

State as of 2026-12-06. Branch `prerelease/0.0.9-rc.3`, tag `v0.0.9-rc.9`. The ISO is built by a separate dkbuild
instance; nothing here builds one.

## What changed since rc.8

- Service defaults: optional `*.toml` drop-ins in `/usr/lib/dkinstaller/services.d/` and
  `/etc/dkinstaller/services.d/` (SPEC.md, "Service defaults"). With none, `boot.d` decides, as before.
- `tty1` is always on and fixed, with or without a `dktty1`.
- The screens default SELinux to **permissive** (an answers file without the key keeps the image's config).
- An image with SELinux gets a dklilo entry "(SELinux permissive)" with `enforcing=0`. Only dklilo.
- `/tmp` of the new system is labelled.

## SELinux enforcing does not boot yet

Seen on a real machine: an enforcing boot stops before dinit's first `[ok]`. The likely cause, from the logs and not
proven by a test: the dkinitramfs hook `50-selinux` sets enforcing inside the initramfs, after which `/init` may not
run busybox. Proposed fix (packages, not the installer): load the policy permissive, `setenforce 1` in the `selinux`
service after `restorecon`.

The image also had these label faults, sent to dkbuild: dinit's path in `fenriros.fc`, daemons in `/usr/sbin` that the
policy expects in `/usr/bin`, no label for elogind, `/dev`, `/run` and `/run/dbus` never relabelled, `semanage` missing
its Python modules. Permissive boot with those fixed by hand still logged 12 denials. Enforcing console and greeter
logins have never been tried.

Make enforcing the default again once an enforcing boot and login work.

## Verified, and not

Verified: `zig build test` passes. **Nothing in rc.9 has run on an ISO.** The services screen and install steps with a
drop-in file present have no test. The permissive boot entry was added by hand to one machine and passed
`dklilo check`; it was not booted from the menu (the same `enforcing=0` typed at the menu did boot).

## Open issues

- An answers file with `[ssh]` that enables sshd only through `[services]` is treated as sshd off: no lockout check,
  no host keys.
- Nothing warns when a `ttyN` is unticked without a matching `dkttyN`.
- Root login hang on the serial console, seen once on rc.6-era testing, not reproduced.
- `docs/live-greetd-leftovers.md` and `docs/bugs/08-live-greetd-leftovers.md` still describe the old `/etc/issue`.
- Not written: a test that dkinitramfs runs after the copy and packages and before the SELinux finish steps.
- Planned, not started: essential vs recommended services, with "needed by X" from the dependency data.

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
