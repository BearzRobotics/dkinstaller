# Handoff: dkinstaller 0.0.9-rc.10

State as of 2026-12-07. Branch `prerelease/0.0.9-rc.3`, tag `v0.0.9-rc.10`. The ISO is built by a separate dkbuild
instance; nothing here builds one.

## What changed since rc.9

- The `selinux` service can be unticked: it is the same as SELinux disabled.
- Conflicting services that are both ticked are red.
- `elogind-prepare` and `selinux-dev` are not listed as services.
- An answers file that enables sshd only through `[services]` now gets the lockout check.
- `/etc/dkinstaller/target-repositories` becomes the installed `/etc/apk/repositories`.
- `dksysconf --root TARGET run --all` runs after the packages, before the initramfs and the labelling.

## SELinux

dkbuild reports (2026-12-07) that an enforcing boot of the test machine reached the desktop with
selinux-policy-targeted r6, with `xdm_t` and `local_login_t` permissive. The screens still default to permissive:
make enforcing the default again once a fresh install boots and logs in under it (the user's call).

## Verified, and not

Verified: `zig build test` passes (158). On the test machine, `setfiles` given the policy's `file_contexts` path also
reads `file_contexts.subs_dist`. **Nothing in rc.10 or rc.9 has run on an ISO**: the red text, the selinux tick,
the repositories copy and the dksysconf step are unit-tested only. The services screen with a `services.d` drop-in
present has no test.

## Open issues

- Unticking `elogind` does nothing while `greetd` is on: the image's greetd `depends-on: elogind`.
- The install log is copied after the labelling, so that one file has no label.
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
