# Autoinstall

`dkrescue-install --auto` installs with no screens and no typed confirmation.
Because that erases a disk by itself, it needs **all** of these:

1. `dkinstall.auto=1` on the kernel command line;
2. an answers file that says `[install] confirm_erase = ...` and names the disk
   the plan will erase;
3. a target that is not the live medium (and, being mounted, not the medium the
   answers file was read from).

If any is missing or wrong the installer prints which, erases nothing and
starts the normal screens. So does an answers file that is missing, doesn't
parse, or can't be turned into a plan. Nothing else triggers an unattended erase.

## Kernel parameters

| Parameter | Meaning |
|---|---|
| `dkinstall.auto=1` | Allow `--auto` to run. Without it `--auto` exits 0 and does nothing. |
| `dkinstall.answers=/path` | Answers file on the live system (absolute path; no URLs: the install is offline). |

## Where the answers file is looked for

In this order, the first that exists wins:

1. `--answers FILE`, or `dkinstall.answers=PATH`. If given and missing, there
   is no fallback: the normal installer starts.
2. `<live medium>/install/answers.toml` (`/run/live/medium`): bake it into the
   ISO.
3. `dkinstall.toml` at the root of a medium that is already mounted (`/mnt`,
   `/media`, `/run/media`, one directory down), else of each unmounted
   iso9660/vfat/ext4/exfat device in turn (mounted read-only at
   `/mnt/dkinstall-auto`; label does not matter; the live medium and loop
   devices are skipped; ext4 with `noload`, so no journal is replayed). Any USB
   stick or second virtual disk will do.

## What it does

No screens. Progress goes to the console, the log is
`/run/dkrescue-install/install.log` (copied to `/var/log/fenriros-install.log`
on the new system). Exit code 0 when the install worked, 1 when a step failed.
Steps marked soft (SELinux, packages, network files, `[post]`) only warn.

At the end, after unmounting: `when_done = reboot` (default), `poweroff`, or
`shell` (a shell on the console). On failure a shell is left and the log path
printed.

## Users

The first user is `user` and `user_hash` in `[system]`. It is an administrator (in the wheel group, so it can use sudo)
unless `user_admin = false`. More users are `[[users]]` tables, each with a `name`, a `hash` and `admin` (default
false):

```toml
[[users]]
name = "bob"
hash = "$6$saltsalt$bobbobbobbob"
admin = false
```

Every user is in the device groups (video, render, ...). Names must differ from each other, from `root` and from the
accounts already in the image. The ssh key and `.ssh` belong to the first user only.

## Complete example

`tests/auto/example.toml` (the unit tests plan it, and check that this copy matches):

```toml
# dkinstall.toml: a complete autoinstall answers file (docs/AUTOINSTALL.md).
# Passwords are crypt(3) hashes: openssl passwd -6

[install]
# The disk: a kernel name (nvme0n1) or a path (/dev/nvme0n1). With --auto also first-nonremovable
# (first installable disk not on USB) or largest (biggest installable disk).
disk = "largest"
# Existing partitions instead: partitioning = "existing" and a [partitions] section.
# Beside another system: partitioning = "free-space" adds one root partition in the unused space of a
# GPT disk (UEFI only) and shares its EFI System Partition. [partitions] may then only name esp.
partitioning = "auto"
# auto (the default): install for the way the live system booted. bios: install for BIOS/legacy boot
# even when the live system booted with UEFI. (There is no "uefi": a BIOS boot cannot make UEFI boot entries.)
#firmware = "auto"
# The root filesystem: ext4 (the default), ext3, ext2, btrfs, xfs or
# zfs (dklilo, on an image with the ZFS packages). With dklilo, xfs and zfs get their own /boot: made by the installer
# with "auto" and "free-space"; with "existing", give a [[partitions.mount]] at /boot. A filesystem whose tools are not on
# the live disc, or that the installed system cannot boot from, is refused with the reason (SPEC.md 5.3.4).
#root_fs = "ext4"
# REQUIRED for an autoinstall. Must name the disk the plan erases: its path, its
# kernel name, or a /dev/disk/by-id/... link to it. A selector is not enough.
confirm_erase = "/dev/nvme0n1"
# Needed, besides the above, to erase or format an NTFS, ReFS or BitLocker volume, a Windows recovery
# or dynamic-disk partition, or the partition with Windows Boot Manager. Without it the install is
# refused. Back up first, and save the BitLocker recovery key somewhere else.
#erase_windows = false
# Needed for a BIOS install on chosen partitions when Windows or NTFS data stays on the disk that gets
# the boot loader: its startup code is replaced, and a BIOS Windows may then not start. Separate from
# erase_windows.
#replace_windows_boot_code = false
# dklilo only: an extra boot menu entry that stops at a text login instead of the desktop (the image needs its
# text-boot service).
#text_login_entry = false
# Encrypt the root (LUKS2): partitioning = "auto" with dklilo, not zfs, on an image with cryptsetup-initramfs
# and age. The installer makes the passphrase and keeps it only encrypted to this key (ssh-ed25519 or ssh-rsa).
#encrypt_public_key = "ssh-ed25519 AAAA... you@example"
# Also write the encrypted passphrase to this path on the live system.
#encrypt_key_output = "/run/disk-passphrase.age"
# btrfs on the whole disk, or zfs anywhere, with dklilo is laid out for system snapshots. false: same layout,
# but the new system is told not to take any. Default true.
# system_snapshots = false

# reboot (default), poweroff or shell, after everything is unmounted.
when_done = "reboot"

# Mount points work with every partitioning (root_options only with "existing"; with "auto", only other
# disks). Partitions may be on any disk (device may also be a drive without partitions, or an NTFS
# partition, which is only kept); each is kept unless format = true
# (/boot, /var, /opt and /root must be formatted). An autoinstall formats only on the confirmed disk.
#[partitions]
# With "free-space" only: first shrink this NTFS partition and give the new system this many GiB. Back up first.
#shrink = "nvme0n1p3"
#shrink_gib = 60
#root = "nvme0n1p3"
#esp = "nvme0n1p1"
# true (the default) formats the root. false keeps its filesystem and files (ext2/3/4, btrfs or xfs;
# not with systemd-boot): the system is copied over them, replacing files with the same names, and
# root_fs is ignored. Refused if /home there has the live user's folder.
#format_root = true
#root_options = "defaults,noatime"
#[[partitions.mount]]
#device = "sda1"
#at = "/home"
#options = "defaults,nofail"
#[[partitions.mount]]
#device = "nvme0n1p4"
#at = "/var"
#format = true
#fs = "ext4"

[system]
hostname = "node01"
domain = "lab.example"
root_hash = "$6$saltsalt$rootrootrootroot"
user = "admin"
user_hash = "$6$saltsalt$useruseruseruser"
timezone = "Europe/Berlin"
keymap = "de"
ntp = true
firewall = true
# permissive, enforcing or disabled; needs the SELinux policy in the image.
# Left out: the image's /etc/selinux/config stays as it is. The screens default to enforcing.
# Enforcing falls back to permissive if the new system cannot be labelled.
selinux = "enforcing"

[services]
# Names of dinit services in the image (/etc/dinit.d, /usr/lib/dinit.d).
enable = ["sshd"]
disable = ["bluetoothd"]

[ssh]
enable = true
root_login = "no"
password_auth = false
# Public key for the new user; an authorized_keys line.
authorized_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl admin@lab"

[network]
# guided, copy (the live session's NetworkManager connection), manual
# (nothing configured, network services off) or manual-shell (not possible
# unattended: it is only logged as skipped).
mode = "guided"
dns = ["1.1.1.1", "9.9.9.9"]
search = "lab.example"
wifi_ssid = "Office"
wifi_psk = "a passphrase here"
wifi_hidden = false

[[network.iface]]
name = "eth0"
kind = "static"
address = "192.168.1.5/24"
gateway = "192.168.1.1"

[[network.iface]]
name = "eth1"
kind = "dhcp"

[[network.iface]]
name = "eth2"
kind = "disabled"

# Extra packages from a repository medium (apks/<arch>/ on /mnt/cdrom or --repo).
# Without such a medium the install is refused, so the section is commented out.
#[packages]
#install = ["curl", "htop"]
#keep_repo = false
# Only for a medium signed with a key the system does not already trust.
#trust_medium_key = false

[post]
# Run after the system is set up and BEFORE the boot loader is installed (so
# they cannot edit dklilo.conf or grub.cfg), each with sh -c in a chroot of the
# new system (/proc is not mounted).
# A failing command is a warning, not an error.
commands = ["echo \"installed by dkinstall\" > /etc/motd", "ln -sf /usr/share/zoneinfo/Europe/Berlin /etc/localtime"]
```

Not covered: no locale (only keymap and timezone); no
by-label disk selection; `manual-shell` network is skipped when unattended.
Things that are refused before anything is written: a user name the system
already has, a time zone that isn't in the image, a repository whose signing
key the image doesn't trust (unless `[packages] trust_medium_key = true`), and
`password_auth = false` without an `authorized_key` (a `generate_key` pair
doesn't count; set `[ssh] allow_lockout = true` to go on).

The WiFi passphrase is the one secret in plain text (it has no hash form); it
is never printed or logged, but keep the file private.

## Encrypted root

No passphrase goes in the answers file. With `encrypt_public_key` the installer
generates one (30 characters, groups of five), encrypts it to your SSH public key
with `age`, and writes the result:

- to `/boot/disk-passphrase.age` on the new system;
- beside the answers file as `disk-passphrase-<hostname>.age`, when that file was
  found on a removable drive;
- to `encrypt_key_output`, if set;
- on the console or serial line at the end.

The machine asks for the passphrase at every boot, so the first boot needs
someone who has decrypted it:

    age -d -i ~/.ssh/id_ed25519 disk-passphrase.age

Then change it with `cryptsetup luksChangeKey` and delete the file.

## Try it without erasing anything

    dkrescue-install --auto --cmdline tests/auto/cmdline-auto \
        --answers tests/auto/example.toml --probe tests/probes/uefi-services.json --dry-run

## What the image has to do

Something must run `dkrescue-install --auto` on boot of the live system, as
root, on the console: for example a dinit service that depends on
`loginready`, started only when `/proc/cmdline` contains `dkinstall.auto=1`
(the launcher exits 0 at once otherwise), with the console as its output. It
needs `mount`, `lsblk`, `chroot`, `reboot` and `poweroff` on the live system.
