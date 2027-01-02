# dkrescue-install — Specification

Status: **Draft v0.1** (program version 0.0.9-rc.24). Anything marked **OPEN** is an undecided question.
Resolve it here before writing code that depends on it.

---

## 1. Vision

A text-mode installer that puts DKRescue on a computer's disk, run from the
live disc. It does what a person following the build posts would do by
hand (partition, format, copy the system, write `fstab`, set up users and
install the bootloader), and it shows every one of those steps as the
command it runs.

It's written for someone who could do the install by hand and wants to see
what's being done: every action is a visible, logged shell command, and
`--dry-run` lists them all without running any. If something fails
halfway, the log shows exactly where, and the rest can be finished by hand.

## 2. Goals and non-goals

### Goals (v1)

- Install DKRescue to a whole disk, on UEFI and BIOS machines.
- Automatic partitioning (erase the disk) and manual partitioning (with
  `cfdisk`).
- Copy the system exactly as it is on the disc, unaffected by anything done
  in the live session.
- Set the hostname, root password, the users, timezone and console keymap.
- Install dklilo, with a working `dklilo.conf`.
- Work on the kernel console at 80×24 with 16 colours, on dkde-console,
  and over a serial line.
- `--dry-run` and an answers file for unattended, repeatable installs
  (used for testing; see 8).

### Non-goals (v1)

- Moving another system's partitions, or shrinking anything but NTFS (5.3.9), to make room.
- LVM or RAID as the install target. (Encrypted root: only as in 5.3, "Encrypted root".)
- A graphical installer.
- Network installs. The system itself comes from the live medium. Extra packages and an upgrade (5.10) come from a mounted package repository (a disc or USB stick) or, only when the user chooses it and the live system is online, from the live system's own repositories. (WiFi and DHCP settings written to the new system, 5.9, are configuration, not a download.)

## 3. Constraints

- **Windows is protected.** Before planning anything, the installer looks for NTFS, ReFS and BitLocker
  volumes, Windows recovery and dynamic-disk partitions, and Windows Boot Manager on FAT partitions
  (mounted read-only, on UEFI and BIOS). NTFS is not mounted, so an NTFS data disk counts too; a
  Microsoft reserved partition alone does not. A plan that erases or formats any of these needs the
  phrase `erase windows`, typed before the disk's name, or `[install] erase_windows = true` in an
  answers file (also needed with `--yes-really-erase` and autoinstall). `cfdisk` is not covered: its
  screen warns first. A BIOS install on chosen partitions that would keep any of them on the disk
  getting the boot loader (which replaces that disk's startup code) is refused unless the phrase
  `replace boot code` is typed, or `[install] replace_windows_boot_code = true` is set. When any of these stays on the computer, a screen before the final
  confirmation explains Fast Startup, the clock, the BitLocker recovery key and backups (unattended
  installs print it). With Secure Boot on, the checks screen says the installed system won't start.
- **GRUB** enables os-prober (`GRUB_DISABLE_OS_PROBER=false`) and gets the live system's `/run/udev`,
  read-only, while it is set up. os-prober looks at other partitions.
- **Beside Windows** (5.3.6, since 0.0.9): neither the install nor either boot menu entry has been
  tested with a real Windows.


DKRescue's CONSTRAINTS.md applies, and these follow from it:

- **Never touches a disk on its own.** The installer runs only when started
  by hand, as root. Nothing is written to any disk before the summary
  screen (5.5) is confirmed by typing the disk's name.
- **The live disc is never offered as a target,** nor is any disk with a
  mounted partition.
- **Offline by default.** The system comes from the live medium; packages from a repository medium the user has mounted (5.10). The network is used only when the user picks *Online repositories* (or `[packages] online = true`), and then only for apk.
- **Static.** On musl, `dkrescue-install` is one statically linked binary.
- **Runs on baseline x86-64**, like everything else on the disc.

## 4. Stack

| Layer | Choice | Notes |
|---|---|---|
| Language | **Zig 0.17.1** | Pinned in `build.zig.zon`, as in dklilo and dkde. |
| Terminal UI | **libvaxis**, or a small terminal layer of our own | See 4.1. |
| Disk information | `lsblk --json` and `blkid`, parsed with `std.json` | Both from util-linux, already on the disc. |
| Disk changes | `wipefs`, `sfdisk`, `mkfs.vfat`, `mkfs.ext4`, `cfdisk` | Run as commands; see 6. |
| System copy | `unsquashfs` | From squashfs-tools, on the disc for the ISO build. |
| Users | `useradd -R`, `chpasswd -R`, `userdel -R` (shadow) | `-R` works on the target without a chroot. |
| Bootloader | `dklilo install-uefi`, `install-bios`, `check` | |
| Build | `zig build` | |

### 4.1 Terminal UI library

A third-party TUI library is allowed if it's pure Zig (or links only what
can be built statically), builds with Zig 0.17.0, and is pinned by hash.
**libvaxis** is the first choice: it's pure Zig, handles terminal capability
detection and key decoding, and draws with Unicode box characters.

If it doesn't build with Zig 0.17.0, the installer uses its own small layer
instead: raw mode through `termios`, ANSI escape sequences for drawing,
and a key decoder for the sequences the Linux console, xterm-compatible
terminals and serial terminals send. The installer only needs lists,
text fields, a password field, a progress view and message boxes, so that
layer stays small.

**Decided:** the installer uses its own layer (`src/ui/term.zig`), so there
is no third-party dependency to pin. libvaxis was not tried on Zig 0.17.0.

**Rendering rules,** whichever is used:

- Works at 80×24, the size of the console with the largest default font,
  and of a serial line.
- 16 colours only, and readable without colour (selection is also shown
  with reverse video).
- Box drawing with Unicode line characters, which every console font on the
  disc has. `--ascii` switches to `+-|` for terminals that lack them.
- Keyboard only: arrows, Tab, Enter, Esc, and letter shortcuts shown on
  screen. No mouse needed.

## 5. The installation, step by step

The installer is a sequence of screens. Esc goes back one screen at any
point before 5.5. Nothing is written until 5.5 is confirmed.

### 5.1 Checks

- Running as root; otherwise it exits with a message.
- Running from the live disc: `/run/live/medium/live/rootfs.sfs` exists.
  Otherwise it exits: installing from an installed system isn't supported.
- **Firmware:** UEFI if `/sys/firmware/efi` exists, BIOS otherwise. Shown on
  the screen, because it decides the partition layout and the bootloader
  install.
- On UEFI, `/sys/firmware/efi/efivars` must be mounted read-write, so
  dklilo can create the boot entry. If it isn't, the installer says so and
  offers a removable-media install only (5.6).
- After a UEFI boot, a **Boot mode** screen follows the checks: UEFI (as
  detected, the default) or BIOS, for machines that boot both ways. BIOS makes
  every later choice, the plan and the install as after a BIOS boot (answers
  file: `[install] firmware = "bios"`). A BIOS boot gets no such screen.
- Every external program the plan will run exists (6.3). A missing one is
  reported by name before anything else happens.

### 5.2 Disk

A list of every disk that can be a target, with path, size, model,
transport (NVMe, SATA, USB) and the partitions and filesystems on it, from
`lsblk --json --bytes`. Not listed, with the reason shown below the list:

- the disk holding the live medium (the parent of the device mounted at
  `/run/live/medium`)
- disks with any partition mounted or in use (anything on top of the disk or a
  partition: LUKS, LVM, RAID, device-mapper)
- loop, RAM, zram and optical devices, and read-only disks
- disks smaller than the minimum size (5.2.1)

A disk that holds partitions or a recognizable filesystem is marked
**"contains data"**, and shows what was found, for example
`NTFS "Windows"` or `ext4 "home"`.

#### 5.2.1 Minimum size

The ISO build writes the system's uncompressed size, in bytes, to
`live/rootfs.size` next to `rootfs.sfs` (`du -sb` of the tree being
packed). The minimum disk size is that, plus 512 MiB for the ESP, plus 25%
free space for the installed system to use, rounded up to a whole GiB.
**OPEN:** add the `rootfs.size` step to the ISO post.

### 5.3 Partitioning

Four choices (the fourth is 5.3.6):

- **Erase the disk and partition it automatically** (5.3.1)
- **Partition by hand with `cfdisk`** (5.3.2)
- **Use the existing partitions** (5.3.3), for a disk already partitioned
  with `fdisk`, `gdisk`, `parted` or anything else. Offered only when the
  disk has a partition table.

#### 5.3.1 Automatic layout

Always GPT:

| # | Size | Type | Filesystem | Mounted at |
|---|---|---|---|---|
| 1 | 1 MiB | BIOS boot (`21686148-6449-6E6F-744E-656564454649`) | none | |
| 2 | 1 GiB, or 512 MiB on a small disk | EFI System | FAT32, no label | `/boot/efi` |
| 3 | the rest | Linux filesystem | ext4, no label | `/` |

The ESP is 1 GiB (room for more kernels and initramfs images, which systemd-boot
keeps there, and firmware updates) when the disk is at least 32 GiB, where the
extra 512 MiB is under 2% of it, and at least the minimum size (5.2.1; with the
2 GiB `/boot` of the layouts that have one) plus 512 MiB; otherwise 512 MiB, as
the minimum size assumes. The same holds for the layouts with a `/boot`
partition (encrypted root, ZFS, snapshots). The summary shows the size chosen.

Partition 1 is created on **both** firmware types: it's where dklilo's
stage 2 lives on BIOS machines, and it costs 1 MiB. Partition 2 is likewise
created on both, so a disk installed on one kind of machine also boots on
the other once the matching dklilo half is installed. Partitions are
aligned to 1 MiB. No swap partition is made (the installed system has zram swap); a
swap partition can be used with existing partitions (5.3.5).

The layout is written with one `sfdisk` script, after `wipefs -a` on the
disk. The script is shown in the summary (5.5).

#### 5.3.2 Manual partitioning

- The installer runs `cfdisk` on the chosen disk and waits for it to exit.
  **This is the one step that writes before the summary screen,** because
  the user is driving it: the screen before it says so, and asks for the
  disk's name to be typed, as 5.5 does.
- When `cfdisk` exits, the disk is probed again and the installer
  continues exactly as in 5.3.3.

#### 5.3.3 Existing partitions

Nothing is written at this point: choosing partitions only fills in the
answers.

- The installer lists the disk's partitions (number, size, type,
  filesystem, label) and asks which is **root**, and, on UEFI, which is
  the **EFI System Partition**. The ESP is preselected if exactly one
  partition has the EFI System type.
- For each partition chosen, it asks whether to format it. A root that holds
  ext2, ext3, ext4, btrfs or XFS may be kept, files and all, and keeping is
  preselected; the summary warns that the system is copied over what is there.
  Otherwise it is formatted, and the filesystem is asked for only then (not
  before the partition is chosen). In an answers file formatting stays the
  default (`format_root = false` keeps). A kept root is refused with
  systemd-boot (it moves `/boot` to the ESP), and, unless `/home` is separate,
  checked read-only for the live user's folder (which the install would delete)
  and, when an SSH key is set up, the new user's `.ssh`. Free space and XFS
  features GRUB can't read are not checked. Not formatting an existing ESP is the
  default, so other systems' bootloaders on it are kept. An unformatted ESP
  must already hold a FAT filesystem.
- **Checks,** with the reason shown when one fails:
  - root is at least the minimum size (5.2.1), less the ESP's share
  - on UEFI, the ESP has the EFI System type and is at least 100 MiB
  - for BIOS on a GPT disk, a BIOS boot partition exists (at least
    1 MiB); on an MBR disk, the gap before the first partition is large
    enough for dklilo's stage 2 (`dklilo install-bios` itself refuses if
    not; it has no read-only `--check` yet, see 12.6, so a failure shows up
    at the bootloader step, after formatting)
  - the BIOS boot partition is neither root nor the ESP. One that is not
    already typed as BIOS boot is retyped only if it is 1 to 16 MiB and has no
    filesystem, because its contents are overwritten
- **Wrong partition type:** a partition made with `fdisk` and left as
  "Linux filesystem" when it was meant to be the ESP or the BIOS boot
  partition is common. The installer offers to set the correct type. That
  becomes one `sfdisk --part-type` step in the plan, shown in the summary
  like every other change, so it's written only after confirmation.
- No partition is created, resized or deleted in this path.
- **A shrunk Windows partition** (also in unused space): cfdisk's Resize changes the table only. Each partition's
  NTFS boot sector is read, and one that records a larger filesystem than its partition stops the install, after
  cfdisk and again in the plan, unless that partition is itself formatted.

#### 5.3.4 Root filesystem (0.0.6)

The root can be ext4 (the default), ext2, ext3, btrfs, XFS or ZFS. The screen
**lists all of them**; one that cannot be used is shown greyed, with the reason,
and cannot be picked. A filesystem is available when all three checks pass:

1. **The tools are on the live disc.** Each filesystem needs programs from a
   package. If one is missing the reason reads, for example, `the live disc is
   missing mkfs.btrfs (package btrfs-progs)`. The checks use `PATH` of the live
   system; the installer does not install packages.
2. **The installed system can mount it.** The installer reads the target's
   kernel config (`/boot/config-<kernel>`): `=y` means built in. A filesystem
   that is only a module needs an initramfs, so the image must have
   `dkinitramfs`; the initramfs step is then required, and no boot entry is
   written without it. ZFS has its own conditions ("ZFS root", below).
3. **The chosen boot loader can read `/boot`.** dklilo reads ext2/3/4, btrfs
   and FAT but not XFS or ZFS; GRUB also reads XFS; under systemd-boot the
   kernels are on the ESP, so any root works. With dklilo, an XFS or ZFS root
   gets a separate ext4 `/boot` (2 GiB): the installer makes it on the whole
   disk and in unused space, and with existing partitions it is chosen on the
   Mount points screen, which does not go on without it. The boot loader (`bootloader` in
   the answers file: `dklilo`, the default, `grub` or `systemd-boot`) is chosen
   on the screen before this one.

| Choice | Needs on the live disc | Package | Kernel | `/boot` |
|---|---|---|---|---|
| ext4 | `mkfs.ext4` | e2fsprogs | built in | on root |
| ext3 | `mkfs.ext3` | e2fsprogs | built in (the ext4 driver) | on root |
| ext2 | `mkfs.ext2` | e2fsprogs | built in (the ext4 driver) | on root |
| btrfs | `mkfs.btrfs` | btrfs-progs | built in from linux r4 (a module before) | on root |
| XFS | `mkfs.xfs` | xfsprogs | built in from linux r4 | on root with GRUB, on the ESP with systemd-boot, its own partition with dklilo |
| ZFS | `zpool`, `zfs` | zfs | module; needs an initramfs with ZFS | its own partition (see "ZFS root") |
| FAT32 | `mkfs.vfat` | dosfstools | built in | the ESP only (never the root) |

`mkfs.vfat` (the ESP, 5.3.1) and `mkfs.ext4` are required programs, on every
live disc.

Formatting: `mkfs.ext{2,3,4} -U <uuid>`, `mkfs.btrfs -f -U
<uuid>`, `mkfs.xfs -f -m uuid=<uuid>`. When GRUB is the boot loader, XFS is made
with `-i nrext64=0,exchange=0 -n parent=0` (since 0.0.7): GRUB 2.12 cannot read
XFS with those features, which `mkfs.xfs` 7.x turns on by default. The fstab line carries the type
and `0 0` as the fsck pass for btrfs, XFS and ZFS (`1 1` for ext2/3/4). With ZFS the root has no `fstab` line ("ZFS root", below).

The choice is `root_fs` in the answers file (`ext4` by default) and a screen
after the partitioning choice.

#### 5.3.5 Mount points and other drives

With existing partitions (also after `cfdisk`), a **Mount points** screen
follows the partition choices. With the other layouts the same screen, named
**Other drives**, follows the root filesystem when there is a partition it can
offer: with a whole-disk install none of that disk's; with unused space, those
on that disk are only kept. There `/boot` and options for `/` are not offered,
a ZFS root has no `/home` dataset when a drive is mounted at `/home`, and the
drives are not encrypted.

A formatted data drive (not `/boot`, `/var`, `/opt`, `/root`, `/home` or `/tmp`)
is given to the first user (`chown` of its top directory); a kept one is left as
it is.

A drive with no partitions is offered whole. Kept, its filesystem is mounted as
it is; formatted, it first gets a GPT table with one partition. An NTFS
filesystem can be kept (not formatted as NTFS), not on `/boot`, `/var`, `/opt`,
`/root`, `/home` or `/tmp`. It goes into `fstab` as `ntfs3` with
`defaults,noatime,nofail,uid=1000,umask=022` (the files belong to the first
user), needs `nofail`, and the installer never mounts it. It adds partitions, from any disk but the live
medium's, to the new system's `fstab`, and sets mount options for them and for
`/`. `cfdisk` runs only on the target disk: other disks are partitioned
beforehand. Answers file: `[partitions] root_options` and
`[[partitions.mount]]`.

- A partition is **kept** unless formatting is chosen. `/boot`, `/var`, `/opt`,
  `/root` and what is under them are always formatted (the install writes
  there). A kept partition holds ext2/3/4, btrfs, XFS or FAT (not FAT on
  `/home`). Files in a kept home directory are not given to the new user's ID.
- The copy leaves kept partitions out (`unsquashfs -excludes`), so their files,
  owner and permissions stay, and what the image has at that path is not put
  there. The user and ssh steps still write to a kept `/home`. SELinux labelling
  skips kept partitions other than `/home` (a first-boot relabel, used when the
  image has no `setfiles`, does not skip them).
- A kept `/home` is looked at before anything is changed: no directory named
  like the live user (it is removed with that user) and, when an ssh key is to
  be set up, no `.ssh` of the new user.
- Nothing is mounted at or under the live user's or the new user's home
  directory.
- Refused: `/etc`, `/usr`, `/bin`, `/sbin`, `/lib*` (needed before `fstab` is
  mounted, with no initramfs), `/proc`, `/sys`, `/dev`, `/run`, anything under
  `/boot`, and formatting an EFI System or BIOS boot partition.
- **Swap** (existing partitions only; since 0.0.9): `swap` typed instead of a
  mount point (`at = "swap"` in the answers file) makes a partition, on any disk,
  swap space. It is filled in for a partition typed "Linux swap" (GPT
  `0657FD6D-A4AB-43C4-84E5-0933C84B4F4F`, MBR `0x82`) or holding swap space.
  Formatted, it gets `mkswap -L swap -U <uuid>` (`mkswap` is then needed on the
  live disc); kept, it must already hold swap space (cfdisk's type alone writes
  none) and its UUID is used. Each gets the line `UUID=<uuid>  none  swap
  defaults  0 0` (options may be given in the answers file), and is not
  mounted, copied to, left out of the copy or labelled. Any number may be used.
  Not the root, ESP or BIOS boot partition, not a drive without partitions, and
  not beside a layout the installer makes (5.3.1).
- `/boot` must be on the target disk, at least 256 MiB, on a filesystem the
  boot loader reads; not with systemd-boot, whose `/boot` is the ESP. With
  dklilo its kernel paths are relative to that partition, and `install-bios`
  gets `--config-partition`. The root filesystem choices are the same as
  without it.
- Without typed options a mount gets `defaults,noatime`, plus `nofail` unless it
  is at or under `/boot`, `/var`, `/opt`, `/root`, `/home` or `/tmp`. The screen
  fills these in to be edited.
- Options are a comma-separated list. The install mounts with them too (with
  `rw,exec,suid,dev` added), so that `subvol=` means the same during the install
  and after. Options that were typed are tried with a
  mount **before the copy**: the new system's boot stops if `mount -a` fails.
  (`nofail` lets it start without that disk.)
- With a separate `/var` or `/var/log`, the installed `filesystems` service
  (which runs `mount -a` at boot) logs to `/run/dinit-filesystems.log` instead
  of `/var/log`, where the mount would hide it. `/run` is cleared at each boot.
  A separate `/var` also leaves an empty `/var/log` on the root: a service whose
  log directory is missing never starts.
- Partitions are mounted before the copy, parents first; in `fstab` too, with
  the ESP after them.
- The summary lists every one, and the typed confirmation names those formatted
  on other disks. With no typed confirmation (autoinstall,
  `--yes-really-erase`), formatting on another disk is refused.

#### 5.3.8 What is removed from the new system

After the copy and the extra packages, offline: `live-initramfs`, `dkinstaller`
and `/etc/dkinstaller`, `rescue-tools` (the bundle; its tools stay),
`cryptsetup-initramfs` unless the root is encrypted, and the boot loaders not
chosen (GRUB keeps only this firmware's platform package; `efibootmgr` stays).
A package named among the extra packages stays. The initramfs is made after.

#### 5.3.7 Layout for system snapshots

Made with dklilo on ZFS, wherever its pool is, or on btrfs when the whole disk
is used and the live system has the `btrfs` program. The root can then be rolled back (by
`dksysconf snapshot`, in the image) without losing home folders or logs.

- `/boot` is its own ext4 partition (2 GiB), as with an encrypted root.
- btrfs: subvolumes `@` (`/`, booted with `rootflags=subvol=@`), `@home`,
  `@log` (`/var/log`), `@cache` (`/var/cache`) and `@snapshots`
  (`/.snapshots`), each mounted from `fstab` by `subvol=`.
- ZFS: `rpool/ROOT/fenriros` (`/`), `rpool/home`, `rpool/var` (not mounted),
  `rpool/var/log` and `rpool/var/cache`.
- Another drive mounted at one of these places takes it instead. Nothing can be
  mounted at or under `/.snapshots`.
- A "system snapshots" screen (`[install] system_snapshots`, default true).
  Off, the layout is the same and `/etc/dksysconf/snapshots.toml` gets
  `enabled = "no"`; on, no file is written.

GRUB and systemd-boot keep the plain layout, as do btrfs in free space and on existing partitions.

#### 5.3.6 Unused space (0.0.9)

**Install into the unused space** adds a root partition to the disk (with dklilo on XFS or ZFS, a 2 GiB `/boot`
before it) and changes
nothing else in the table. For a computer that keeps Windows. Answers file:
`partitioning = "free-space"`, with `[partitions] esp` as the only partition key.

- UEFI and GPT only. The disk's EFI System Partition (FAT, at least 100 MiB) is
  shared and never formatted. With several, the one holding Windows Boot Manager
  is used; if that does not decide it, the choice is refused.
- The new partition takes the largest 1 MiB aligned unused stretch
  (`sfdisk --json`), which must be at least the minimum root size (8 GiB when
  `rootfs.size` is unknown). It gets the lowest free number. Nothing is shrunk.
- The table is dumped into the log first, then `sfdisk --append --wipe never
  --wipe-partitions always`, which refuses a partition overlapping another.
- systemd-boot needs an ESP of at least 256 MiB, because it keeps kernels there.
- The advice screen for kept Windows (section 3) applies.

#### 5.3.9 Shrink Windows to make room

For a UEFI machine whose GPT disk Windows fills. Every NTFS partition is checked while probing, with commands that
only read: the boot sector's size, `ntfs-3g.probe --readwrite` (hibernated, or not shut down cleanly) and
`ntfsresize --info` (marked for checking, and the smallest size). Nothing is ever repaired: `ntfsfix` is not run.
The user gives the GiB the new system gets; Windows keeps at least 4 GiB beyond its smallest size. Then the steps,
any of which stops the install: the probe again, `ntfsresize --no-action`, `ntfsresize`, only then `sfdisk -N` with
the new size (the start stays), `ntfsresize --info --force`, and the install into unused space (5.3.6). Needs
`ntfsresize` and `ntfs-3g.probe` on the live disc (package `ntfs-3g`). Answers file: `partitioning = "free-space"`
with `[partitions] shrink` and `shrink_gib`. BitLocker volumes are not shrunk.

#### Encrypted root

Offered after the keymap screen when the whole disk is used, the boot loader is
dklilo, and the image has `cryptsetup`, `dkinitramfs` and the hook
`/usr/lib/dkinitramfs/hooks/pre-mount.d/30-luks` (package
`cryptsetup-initramfs`). Layout: BIOS boot, ESP, 2 GiB `/boot` (ext4, not
encrypted: dklilo reads the kernel there), and the root in LUKS2.

The screens load the chosen keymap on the live console (`loadkeys`) before
asking for the passphrase, which is 8 to 128 printable ASCII characters. It
goes to `cryptsetup` on stdin without a newline, never in a command line or the
log. The initramfs step is then required, no boot entry is written without it,
and every entry has `root = /dev/mapper/luks-UUID` and `rd.luks.uuid=UUID`.
The mapper is closed at the end and after a failure. An answers file asks with
`encrypt_public_key`: the passphrase is generated, encrypted to that SSH key
with `age`, and only that form is written (docs/AUTOINSTALL.md). Free space, existing partitions, GRUB and systemd-boot are not
supported yet.

#### ZFS root

Selectable when the boot loader is dklilo and the image
has `zpool` and `zfs`, the module for its kernel, `dkinitramfs`, the hook
`/usr/lib/dkinitramfs/hooks/pre-mount.d/40-zfs` and the `zfs` service. The pool
takes one partition and needs a separate `/boot`; it does not need the whole
disk. With existing partitions the chosen root partition is wiped and becomes the
pool (its type is not changed), `/boot` is chosen on the Mount points screen, and
mount options for `/` are refused. Another partition holding a pool named `rpool`
that the install leaves alone is refused, because the pool is imported by name.
Whole-disk layout:
BIOS boot, ESP, 2 GiB `/boot` (ext4), and a pool `rpool` (`ashift=12`, lz4,
`acltype=posixacl`, `xattr=sa`, `relatime=on`) with `rpool/ROOT/fenriros` as `/`
and `rpool/home` as `/home`. `/etc/hostid` is made in the new system before the
initramfs, `fstab` has no line for `/`, the entries have
`root = ZFS=rpool/ROOT/fenriros`, the `zfs` service is enabled, and the pool is
exported at the end (also after a failure). Encryption is not offered with ZFS
yet.

A system that has no use for ZFS has `zfs` and `zfs-initramfs` removed (soft,
before dksysconf and the initramfs): `zfs-kmod` is built for one kernel and holds
kernel upgrades back. It stays when the root is ZFS, the `zfs` service or a
`zfs*` package was asked for, or a partition that is kept holds a pool.

An image can carry two kernels: the newest, and one on the newest series OpenZFS
supports (FenrirOS's `linux` and `linux-zfs`; the probe reads each kernel
package's `/usr/lib/kernel-keep/<package>.manifest`, which names its
`vmlinuz-*` and its module directory, and looks for `extra/zfs.ko` there). A
system that keeps ZFS boots the newest kernel ZFS's module is built for, and the
kernel packages without the module are removed with the live disc's packages
(they could not mount the pools). Any other system boots the newest kernel ZFS's
module is not built for (a ZFS kernel only when there is no other); the
ZFS kernel goes with `zfs`, the only package that depends on it, and a plan that
would boot it without ZFS is refused. "Newest" goes by the module directory's
name (the release, `7.4.0-FenrirOS`), not the image's (`vmlinuz-7-FenrirOS`
once named 7.4). dkinitramfs is
given the chosen kernel's module directory (`--release`) when a manifest names
it.

#### Extra boot entries (dklilo)

With `/usr/sbin/plymouthd` in the new system the default entry gets `splash`.
`text_login_entry` (a question, default no, when the image has the `text-boot`
service and greetd or sddm) adds "(text login)" with `nosplash fenriros.text`.

### 5.4 System settings

One screen per item (the passwords and the users each take one screen, not one per field), each with a sensible default:

| Setting | Default | Source of choices |
|---|---|---|
| Hostname | `dkrescue` | Checked against RFC 1123 hostname rules |
| Root password | none (must be entered twice) | One screen, two fields |
| User | none (name and password must be entered) | One screen: name, password, confirmation and an *Administrator* box (ticked for the first user, unticked for added ones). The name is checked against `useradd`'s rules; `root`, names of existing accounts and groups, and names already used here are refused (the live user's is free: it is removed first) |
| More users | none | A *Users* list after the first user: add another, change or remove one, or continue |
| Timezone | `UTC` | `/usr/share/zoneinfo` |
| Console keymap | `us` (the installer writes its keymap service even for this) | `/usr/share/keymaps` |

Every user goes into the device groups (`video`, `render`, ...); only administrators go into `wheel`
(sudo). The first user owns the ssh key and the `.ssh` directory. In an answers file the first user
is `user`, `user_hash` and `user_admin` (default true); more users are `[[users]]` tables with `name`,
`hash` and `admin` (default false). An empty root password
isn't accepted: on an installed system, root is locked if the user prefers
sudo only (**OPEN:** offer "lock root, use sudo" as a choice?).

### 5.5 Summary

Before anything is written, one screen shows:

- the disk, its size and model, and **everything found on it**, in red:
  this is what will be erased
- the partition layout, or the partitions chosen and which will be
  formatted
- the settings from 5.4 (passwords as `set`)
- the full list of commands that will run (scrollable), as `--dry-run`
  would print them

To go on, the user **types the disk's name** (for example `nvme0n1`).
Enter alone does nothing. Esc goes back.

### 5.6 Install

Each step's command is shown as it runs, with its output in a scrolling
area below a progress list. The steps, in order:

1. **Partition and format** (automatic layout): `wipefs -a`, `sfdisk`,
   `udevadm settle` (when udevadm exists: udev removes and re-adds the
   partition nodes after `sfdisk`, and `mkfs` right after could find
   `/dev/vda2` missing, as seen in QEMU), `mkfs.vfat -F 32`,
   `mkfs.ext4 -L dkrescue`.
2. **Mount** root at `/run/dkrescue-install/target`, and the ESP at
   `target/boot/efi`.
3. **Copy the system:** `unsquashfs -percentage -f -d <target> /run/live/medium/live/rootfs.sfs`.
   This copies the disc's system, **not** the running overlay, so nothing
   from the live session reaches the installed system: not the live
   `fstab`, not files created while testing. Progress comes from
   `unsquashfs`'s own progress output.
4. **`fstab`:** written from scratch for the target, by UUID:
   ```
   UUID=<root>   /          ext4  defaults    1 1
   UUID=<esp>    /boot/efi  vfat  umask=0077  0 2
   ```
   followed by the same `proc`, `sysfs`, `devtmpfs`, `devpts`, `tmpfs` and
   `cgroup2` lines as the base system's `fstab` (`/dev` before `/dev/pts`).
5. **Identity:** `/etc/hostname`; `/etc/hosts` with the new hostname;
   `/etc/localtime` linked to the zone; the keymap loaded at boot by a
   service the installer writes, `/etc/dinit.d/keymap` (`loadkeys -q <map>`),
   linked from `/etc/dinit.d/boot.d/keymap`, because lfs-dinit
   (dkrescue-12.3) has none. `/etc/machine-id` is removed if present; the first
   boot creates one.
6. **Users** (`/proc` is mounted in the target from before the root password to
   after `useradd`: under SELinux, libselinux gives the new `/etc/shadow` its label
   through `/proc/self/attr/fscreate` there, else `chpasswd` fails; the image's
   libacl needs it to copy a file's permissions, and without it `useradd -m`
   copies nothing after the first file and still exits 0; unless the home
   directory may be a kept one, every file of `/etc/skel` is then compared with
   the new home, and a difference is a warning): `chpasswd -R <target>` for root; `useradd -R <target> -m -G
   wheel,video,render -s /bin/bash <name>` and `chpasswd -R` for the user;
   `userdel -R <target> -r <live user>`, run **before** `useradd`, removes the live disc's user (read
   from the live `/etc/passwd`: the first login with uid 1000-59999 and a
   `/home/` directory; `rescue` on the rescue image, `live` on dkde).
6a. **Live desktop login** (when the files exist; a failure stops the
   install): `[initial_session]` is removed from `/etc/greetd/config.toml`, and
   `nullok` is taken out of `/etc/pam.d/greetd`. `/etc/issue` is only
   written from the image's own text: when the live system has
   `/etc/dkinstaller/target-issue`, it is copied to the installed `/etc/issue`
   after the packages (a soft step); without that file nothing is written and
   the base-files default stays. An `issue.d` drop-in does not show.
   Likewise `/etc/dkinstaller/target-repositories`, when the live system has it,
   replaces `/etc/apk/repositories` before the extra packages step. After that
   step `dksysconf --root TARGET run --all` runs (soft), when the live system
   and the new one have `dksysconf`: before the initramfs and the labelling.
7. **sudo:** `/etc/sudoers.d/00-wheel` is replaced with
   `%wheel ALL=(ALL:ALL) ALL`. The live disc's password-free policy says in
   its own comment that it must not reach an installed system; this is
   where that's enforced. `visudo -c -f` checks the new file before it's
   kept.
7a. **Configuration** (5.8-5.10): extra packages, services, SSH, network.
8. **Bootloader:**
   - `/boot/dklilo.conf` is written with `root=PARTUUID=<root>` (works
     without an initramfs, since ext4, NVMe, AHCI and VMD are built into the
     kernel), `append = "ro quiet"`, a `-safe` entry with `nomodeset`, and
     `timeout = 50`. The kernel path is the `vmlinuz-*` file found in the
     target's `/boot`.
   - **UEFI:** `dklilo install-uefi --yes <esp-mountpoint>` (dklilo takes the mounted ESP
     directory and finds the device itself) creates the boot entry. If the
     ESP has no `\EFI\BOOT\BOOTX64.EFI` yet, `--removable` is run too, first
     (a boot entry the firmware then refuses is only a warning), so
     firmware that loses its boot entries still finds dklilo. An existing
     `BOOTX64.EFI` (another system's) is never replaced. To know, the probe
     mounts each unmounted FAT partition read-only; one it can't check counts
     as having the file. `bootctl install` writes that path itself, so under
     systemd-boot the file on a kept ESP is saved and put back, and with
     read-only efivars that combination is refused.
   - **BIOS:** `dklilo install-bios --yes <disk>`.
   - **Windows** that stays gets `other = windows` in `dklilo.conf`: on UEFI when
     Windows Boot Manager is on any disk; on BIOS when the target disk is MBR with
     NTFS and no UEFI loader.
   - **GRUB** follows the same order. On UEFI, where only a boot entry can be
     added, it needs `efibootmgr` on the live disc, or the plan is refused.
   - `dklilo check <target>/boot/dklilo.conf` must pass.
9. **Finish:** SELinux mode and labelling (5.8), then the log is copied to the
   target's `/var/log/fenriros-install.log` (6.4, mode 0600), `sync`, unmount the ESP and root, and show "Installation
   complete" with the choice to reboot or return to the live system.

### 5.7 When a step fails

The install stops at the failing step. The screen shows the command, its
exit code and its last output lines, and the path of the log (6.4). The
choices are:

- **Open a shell** (`/bin/sh`, with the target still mounted and its path
  shown), to fix the problem or finish by hand
- **Quit**, which unmounts what the installer mounted

There's no automatic undo: after partitioning, there's nothing to undo to.
The installer never retries a step that changes a disk on its own.

### 5.8 Optional configuration screens (0.0.3)

After the keymap, each screen can be skipped and each starts at "as the
image has it". Everything goes through the plan: the dry run lists it, and
nothing is written before the summary is confirmed. A screen only appears
when the image has what it configures. Services, accounts, the live user,
SELinux, the network stack and the kernel config are read from the image as
the initrd mounts it (`/run/live/rootfs`), so changes made in the live
session don't count; without that mount, the running system is read.

- **Network** (5.9).
- **Services.** Every dinit service of the image with the first comment line
  (or `description =`) of its file as the label, ticked when linked in
  `/etc/dinit.d/boot.d`. Servers that listen on the network are marked.
  Services needed to boot are shown but not switchable. Services that work
  against each other and are both ticked are drawn in red (the screen says so);
  nothing is unticked. In an image with SELinux, the `selinux` service and the
  SELinux mode are one setting: unticked means `disabled`, on the screens and
  for `selinux` in `services.disable` (which refuses `permissive` or
  `enforcing`). `services.d` defaults do not change it. `elogind-prepare`,
  `selinux-dev` and `dkinstall-auto` are not listed. A service whose
  `depends-on`/`depends-ms`/`waits-for` names a service the image lacks
  (the dkde image's `cupsd` needs `avahi-daemon`) can't be enabled: dinit
  stops the boot with "could not load dependency" (seen in QEMU); the same
  goes for a service that needs it through others. Enabling does what
  dkbuild's image step does: `ln -sfn ../NAME boot.d/NAME` (service in
  `/etc/dinit.d`) or `ln -sfn /usr/lib/dinit.d/NAME boot.d/NAME`; disabling
  removes the link. Only differences from the image become steps.
- **Service defaults.** The image may ship `*.toml` drop-ins that say what
  starts ticked, in `/usr/lib/dkinstaller/services.d/` (from packages) and
  `/etc/dkinstaller/services.d/` (the image's own):

      [services]
      enable  = ["dktty2"]
      disable = ["tty2"]

  They are read in that order, by file name within each directory, and a later
  file wins. Over them come the user's ticks or the answers file; unattended
  installs get the defaults too. Ignored: a name the image has no service for,
  switching off a needed service, and switching on one with a missing
  dependency (a `ttyN` then stays on if its `dkttyN` can't be). A file that
  does not parse is skipped whole, with a warning during the install. With no
  drop-ins, `boot.d` alone decides.
- **SSH.** Only when sshd is ticked in the services list (which is where it
  is switched on or off; ticking it is the choice to set it up, so the screens go straight to the
  settings and Esc on the first goes back to the list): root login (`no` default, `prohibit-password`,
  `yes`), password login, and the keys for the new user, on one tick list ("Keys for the new user"):
  - Every key found, one row per key line (a file may hold several), labelled with what
    `ssh-keygen -l` says (size, fingerprint, comment, type) and the file it is in; found keys start
    unticked, the same key twice (type and base64) is one row. Keys are `*.pub` files at the top of a
    medium or in its `keys/` folder (there `authorized_keys` too), on media mounted under `/mnt/cdrom`,
    `/mnt/repo`, `/mnt/usb`, `/media/*`, `/run/media/*` and `/run/live/host/*` (where the live initramfs
    mounts the stick a Ventoy-booted `.iso` is on). Unmounted USB sticks, SD cards and discs (never the
    target disk or the live medium; internal drives only when asked) are mounted read-only at
    `/run/dkinstall-keys/<device>` (NTFS with `ntfs3`, ext4 with `noload`) to look; one without keys is
    unmounted at once, the others when the key screen is left.
  - Paste a key, type a path (a folder opens the browser), browse (`f`, as in dkconsole: typing narrows
    the list, Enter or Right opens a folder, Left or Backspace goes up, Enter takes a file; folders first,
    then key files), or mount a device read-only at `/mnt/dkinstall-keys`: what is added that way comes
    ticked.
  - Generate a pair (ed25519, the fingerprint is shown on the last screen), with or besides given keys,
    and optionally back it up to a folder on a stick (`[ssh] key_backup`): after it is made, the pair is
    copied there as `<user>@<hostname>-id_ed25519` and `.pub` (or `-2`... when such a file exists), a
    read-only mount made writable for the copy and read-only again after, then `sync`; a stick the key
    screens mounted is unmounted. A failed copy is a warning: the install goes on, and the pair is still
    in the user's `~/.ssh`.

  A key that `ssh-keygen -l -f` refuses can't be ticked. Settings go in `/etc/ssh/sshd_config.d/10-dkinstall.conf`;
  `sshd_config` is not rewritten except to add
  `Include /etc/ssh/sshd_config.d/*.conf` when it has none. Host keys are made
  with `ssh-keygen -A -f TARGET`. `authorized_keys` is written mode 0600 in a
  0700 `.ssh`, one key per line, chowned inside a chroot. Password login off with sshd on and
  no given key is a lockout: the screen asks for confirmation, the plan refuses
  it unless `allow_lockout` is set. A generated key counts only when it is backed up: otherwise its private
  half (no passphrase) exists only on the new system. An `[ssh]` section on an
  image without sshd is refused.
- **Consoles.** dkconsole's `dktty1`..`dktty12` are optional swap-outs for the agetty
  `tty1`..`tty12`. Every one is a choice in the services list; the image decides which start ticked
  (the defaults: `tty1` agetty, `tty2`..`tty6` dkconsole, `tty7` the graphical login, the rest off). Both
  agetty and dkconsole on the same console is a conflict, a text login on `tty7` clashes with greetd/sddm, and
  no text console and no graphical login at all is a warning (nothing is unticked). Older images (dinit-services up to
  1-r27) start `tty1` from the `boot` service itself, so there it stays on and fixed. `ttyS*` is not offered for switching off.
- **The seat.** `seatd` and `elogind` give the desktop its screen and input devices; only one may run (they fight over
  them), and greetd (r6 and newer) starts after either and starts neither. Both on is a conflict on the services screen and the
  plan refuses it; greetd or sddm on with neither is a warning. The one that is on is written to `/etc/dksysconf/seat`
  (dksysconf's `seat-choice`), and `seat-select apply`, run in the new system when the image has it, makes greetd's PAM
  file match (pam_elogind with elogind only).
- **SELinux.** NTP and the firewall are services, so they are chosen in the
  services list only (the answers file also has `ntp` and `firewall` keys).
  SELinux mode (`enforcing` is the installer's default, as in AlmaLinux; `permissive`,
  `disabled`, or "as the image has it" (answers file without the key): `SELINUX=` in `/etc/selinux/config`, with `sed`).
- **Timezone** must be a file in the image's `/usr/share/zoneinfo` when it
  has one, for the screens and answers files alike. The screen is a list of the image's
  zones with a scroll bar: typing narrows it (`new york` finds `America/New_York`), Enter picks. Without zoneinfo it is a
  text field. **Hostname** is followed by an optional **domain**;
  `/etc/hosts` gets `host.domain host`.

SELinux labelling: when `/etc/selinux/config` and
`/etc/selinux/targeted/contexts/files/file_contexts` exist in the new system
and `setfiles` exists, the last steps run `setfiles -F -r TARGET -e ... 
file_contexts TARGET` (skipping `/proc /sys /dev /run` and the ESP). `setfiles` does not cross into
another filesystem, so every other one mounted there (a separate `/boot` or
`/home`, the ZFS `/home` dataset) is named after `TARGET`.
The same `setfiles` command also runs once before the Users step, when the live
system runs SELinux (`/sys/fs/selinux/enforce` exists) and the mode is not
`disabled`: the user tools run confined there (`passwd_t`, `useradd_t`,
`groupadd_t`) and may read labelled files only, so PAM could not read the new
system's `/usr/lib/pam.d` or its modules in the unlabelled copy and
`chpasswd` failed ("Module is unknown"). It is a warning when it fails; the
last steps label again, for the files made in between.
With the policy but no `setfiles`, the installer writes `/.autorelabel`.
Without the policy the steps are skipped silently (the dry run says they run
only if the policy exists). A labelling failure is a warning, never an
error. When the mode is enforcing it is also fail-safe: if `setfiles` fails, or
the policy is there but `setfiles` is not, the installer writes
`SELINUX=permissive` (and `/.autorelabel`) so the system does not boot
enforcing with unlabelled files. The default boot entry's command line is not
touched (SELinux is the kernel's default security module;
`/etc/selinux/config` decides the mode). With dklilo, an image with SELinux also
gets a "(SELinux permissive)" menu entry that adds `enforcing=0`.

Something has to load the policy at boot, or the mode has no effect (the
installed system boots with SELinux disabled). The image does that with the
dinit `selinux` service (`load_policy -i`, dinit-services r17 or later) and, before init, a dkinitramfs
post-mount hook. When the image has the policy and that service, the installer
links it into `/etc/dinit.d/boot.d/`; the service is never listed on the services
screen. When the image has the policy but no `selinux` service, a soft step
warns at the end that nothing loads the policy. The initramfs is regenerated
after the packages and the policy are installed, before the SELinux finish steps.

Steps can be **conditional** (they run only if paths exist when reached) and
**soft** (a failure is logged and shown as a warning at the end; the screens
ask whether to go on, unattended runs go on). SELinux, repository packages
and network files use them.

### 5.9 Network

First choice: **Guided**, **Copy the live session's connection** (offered when the live
NetworkManager has a connection file), **Manual: configure nothing, network
services off**, **Manual: configure by hand now**, or **Skip** (nothing is
written; the system's own default, DHCP on wired interfaces).

- *Guided*: a list of the interfaces found (from `/sys/class/net`, not `lo`),
  each with its current setting. Pick one to set only that one: DHCP,
  static IPv4/IPv6 (`address/prefix`, gateway, validated), disabled, or back
  to the default. Interfaces you don't pick get no setting. A separate
  entry holds the DNS servers and search domain, and **Done** keeps it all.
  Coming back to the screen shows what was chosen. WiFi, for a wireless interface (scan with `nmcli`, else `iw`; hidden
  network; passphrase typed in a password field; optional test connect on
  the live system). The format follows the stack in the image:
  NetworkManager keyfiles `dk-IFACE.nmconnection` / `wifi-SSID.nmconnection`
  in `/etc/NetworkManager/system-connections` (mode 0600; `[connection]`,
  `[ipv4]`/`[ipv6]` `method`, `address1=`, `dns=`, `[wifi]`,
  `[wifi-security] key-mgmt=wpa-psk psk=`), or, with dhcpcd, lines appended to
  `dhcpcd.conf` (`static ip_address`, `routers`, `domain_name_servers`,
  `noipv4 noipv6` for disabled) and a `network={}` block in
  `wpa_supplicant.conf`. A DHCP interface without DNS needs no file. DNS and
  the search domain apply to WiFi too (with dhcpcd, each wireless interface
  gets an `interface` block). They are added to what DHCP gives. Each server
  goes in its address family's section; a static address of one family
  leaves the other on `auto` if it has a server (a static IPv6 address
  otherwise turns IPv4 off). With dhcpcd a static IPv6 gateway is only noted
  in a comment.
  The WiFi passphrase is never in the dry run, the summary or the log
  (`write` steps with `secret`; an append that prints nothing, with hidden
  stdin: never `tee`, which copies its input to the log). SSID and passphrase
  may not contain `"` or `\`. The optional test connect hands NetworkManager a
  root-only connection file, never a command-line argument.
- *Copy*: `cp -p` of the chosen live connection file into the target.
- *Manual (nothing)*: no files; the network services present
  (networkmanager, wpa_supplicant, dhcpcd) are disabled through the same
  mechanism as the Services screen, which shows them as "off: manual
  network". The dry run says so and the summary warns that the system has no
  network until configured (and that an enabled sshd has nothing to listen
  on).
- *Manual (by hand now)*: after the other configuration and before the
  bootloader a `shell` step pauses the screens and offers a shell in the new
  system (`chroot TARGET /bin/bash -l`, with `/proc /sys /dev /run` bound in
  and always unbound afterwards), or `$EDITOR` on a chosen file, with a
  banner listing the config files of the stack, `ip`, `nmcli` and how to
  enable a service the way the image does. The installer does not touch the
  network services in this mode (the Services screen shows them as "set by
  hand"). Unattended runs (`mode = manual-shell`) only record the intent: the
  step is logged as skipped.
- On the last screen, **S** opens the same shell in the installed system
  (the installer mounts it again and unmounts it afterwards), in every
  install, before the reboot.

### 5.10 Extra packages from a repository medium (0.0.3)

A repository medium has `apks/<arch>/` or `data/apks/<arch>/` (what
`dkbuild discs` writes) with `Packages.adb` or `APKINDEX.tar.gz`; the
public key is `*.pub` next to the packages, in `keys/` of the medium, or in
`apks/<arch>/keys/`; sets are in `packages-sets.txt` or `sets.txt` next to
the index (`name | description | pkg pkg ...`, `#` comments).

Detection: `--repo PATH` (the medium's mount point, or the arch directory;
an error if it is missing or has no layout), else the first of
`/mnt/cdrom /mnt/repo /media/cdrom /run/live/medium-repo /run/live/medium`
that has the layout. If none is mounted, the *Package repository* screen
lists block devices (iso9660, vfat, ext4, exfat, ntfs (mounted with `ntfs3`); not the target disk, not
the live medium, not mounted) and mounts the chosen one read-only at
`/mnt/cdrom`. The *Package source* screen also offers *Online repositories* when the live
system has a default route: apk then uses the live `/etc/apk/repositories` and
`/etc/apk/keys` (`[packages] online = true`; nothing is kept). The *Packages and
upgrade* screen ticks sets, takes other package names, and ticks *Upgrade the
installed system* (`[packages] upgrade = true`): `apk upgrade` runs before the
add, before the initramfs and boot loader, and a step then keeps the kernel's
file names the boot loader was planned with (a copy of the new image and a link for
its modules) if the upgrade changed the kernel. It asks whether to keep
the repository: if so a commented-out line is appended to the new
system's `/etc/apk/repositories` with an explanation. The step runs after
the system copy and before the bootloader:
`apk --root TARGET --no-network --no-progress --repositories-file /dev/null
--repository INDEX --keys-dir KEYDIR add PKG...`, copying the key
into `TARGET/etc/apk/keys` when the repository is kept. An apk failure is a
soft failure.

A medium's key that is not byte-identical to one in the image's
`etc/apk/keys` or `usr/share/apk/keys` proves nothing about where the
packages came from. The screens show its SHA-256 and ask (default no); an
answers file needs `[packages] trust_medium_key = true`.

### 5.11 Autoinstall (0.0.4; TOML answers files since 0.0.5)

Since 0.0.5 the answers file (`--answers`, `--auto`) is TOML, read with toml-zig, and the files it looks for are
`install/answers.toml` and `dkinstall.toml`; earlier releases read an older, non-TOML format that 0.0.5 no longer accepts.

`dkrescue-install --auto` runs the unattended install without a typed
confirmation. It needs all of: `dkinstall.auto=1` on the kernel command line
(else it exits 0 and does nothing), an answers file with `[install]
confirm_erase` naming the disk the plan erases (path, kernel name, or a
`/dev/disk/by-*` link resolving to it; `[install] disk` may be
`first-nonremovable`, `largest` or a path, but a selector never confirms
itself), and a target that is not the live medium (a disk with a mounted
partition, such as the answers medium, is refused as always). A missing or
mismatching gate prints which and starts the normal screens; nothing is
erased. So does an answers file that is missing, doesn't parse, or gives no
plan. Discovery order: `--answers`/`dkinstall.answers=PATH` (no fallback if
missing), `<live medium>/install/answers.toml`, `dkinstall.toml` on an
already mounted medium, then on each candidate device mounted read-only (ext4
with `noload`) at `/mnt/dkinstall-auto`, unmounted again if the gates
refuse. `first-nonremovable` treats USB-transport disks as
removable. At the end, after unmounting, `[install] when_done` = `reboot`
(default), `poweroff` or `shell`; on failure a shell is left and the log path
printed, exit code 1. `[post] commands` run after the system is configured
and before the boot loader is installed, each with `sh -c` in a
chroot (soft steps). The image must start the launcher (docs/AUTOINSTALL.md).

## 6. Architecture

```
probe  ->  answers  ->  plan  ->  (summary)  ->  execute
```

### 6.1 Modules

| Module | Job |
|---|---|
| `probe` | Reads the machine: firmware type, disks and partitions (`lsblk --json`, `blkid -o export`), the live medium, mounts, `rootfs.size`, the `vmlinuz-*` name inside `rootfs.sfs` (so `plan` can stay pure), available keymaps and zones. Returns plain data. |
| `answers` | The user's choices: disk, partitioning, settings. Filled by the UI, or read from an answers file (7). |
| `plan` | **Pure:** turns probe data, answers and caller-supplied UUIDs (random in production, fixed in tests; filesystems and PARTUUIDs are created with these, so `fstab` and `dklilo.conf` can name them before they exist) into an ordered list of `Step`s. No I/O. |
| `execute` | Runs steps one by one, streams output, writes the log, stops at the first failure. |
| `ui` | The screens. Talks only to `probe`, `answers`, `plan` and `execute`. |
| `files` | Generates `fstab`, `hosts`, `dklilo.conf`, sudoers and the `sfdisk` script. Pure: text in, text out. |

`plan` and `files` do no I/O, so every decision the installer makes is unit
tested without a disk.

### 6.2 Steps

A `Step` is a description shown to the user, plus one of:

- a command: an `argv` array, run directly, so no quoting problems with
  paths. The few steps that need a shell run `sh -c` with a fixed script and
  pass paths as its arguments
- a file write: a path and its full contents, from `files`

**Everything the installer does to the target is a `Step`.** `--dry-run`
prints the steps, and the summary screen shows the same list, so what's
shown is exactly what runs.

### 6.3 External programs

The plan records every program its steps use, and 5.1 checks them all
before the first screen. They're all on the live disc: util-linux
(`lsblk`, `blkid`, `wipefs`, `sfdisk`, `cfdisk`, `mount`, `umount`),
e2fsprogs, dosfstools, squashfs-tools, shadow, sudo (`visudo`) and dklilo. The
programs of the optional root filesystems (5.3.4: `mkfs.btrfs`, `mkfs.xfs`, `zpool`,
`zfs`) are **not** required: they are checked only for the filesystem chosen, and a
missing one makes that filesystem unavailable instead of stopping the installer.

### 6.4 Log

Everything (each step, its command line, its output and exit code) goes to
`/run/dkrescue-install/install.log` while installing, and is copied to the
target's `/var/log/fenriros-install.log` at the end. Both are mode 0600.
Passwords never appear
in the log or on screen: they're passed to `chpasswd` on its standard input.

## 7. Command line

| Command | Does |
|---|---|
| `dkrescue-install` | The interactive installer |
| `dkrescue-install --dry-run` | Runs the screens, then prints the plan instead of running it |
| `dkrescue-install --answers FILE` | Takes every answer from `FILE` (TOML format) and skips the screens, **except** the summary and its typed confirmation |
| `dkrescue-install --answers FILE --yes-really-erase DISK` | Fully unattended, for tests. `DISK` must match the disk in `FILE` |
| `--probe FILE` | Uses a recorded probe fixture (`tests/probes/*.json`) instead of reading the machine. For tests and `--dry-run`; refused without `--dry-run` |
| `--auto` | Autoinstall (5.11, docs/AUTOINSTALL.md). `--cmdline FILE` reads the command line from FILE (tests) |
| `--repo PATH` | A package repository medium (5.10) |
| `--chroot-run CMD` | Runs `CMD` in the new system mounted at the install target, with `/proc /sys /dev /run` bound in (for tests and repairs). Refused with `--dry-run`, or when nothing is mounted there |
| `--ascii` | ASCII box drawing |

The answers file holds passwords as hashes (`openssl passwd -6` format),
never in plain text. The one exception is the WiFi passphrase (`[network]
wifi_psk`), which has no hash form; it is never printed or logged. Optional
sections: `[network]`, `[services]`, `[ssh]`, `[packages]`; optional
`[system]` keys `domain`, `ntp`, `firewall`, `selinux` (see src/answers.zig).

## 8. Testing

- **Unit tests** for `plan` and `files`, against probe fixtures modelled on
  `lsblk` output (UEFI and BIOS, NVMe and SATA, empty and Windows disks):
  the steps produced, the `sfdisk` script, `fstab`, `dklilo.conf`, and
  every refusal (the live disk, a mounted disk, a disk too small).
- **QEMU, unattended**, using `--answers` and `--yes-really-erase`:
  - boot the ISO with a blank 20 GB disk, install, power off, then boot
    **that disk alone**, with SeaBIOS and with OVMF, to a login prompt.
  - **Untouched-disk check** (CONSTRAINTS.md): attach a second disk with
    known contents, install to the first, and compare the second's checksum
    before and after.
- **QEMU, interactive**, once per milestone: the screens at 80×24 on the
  kernel console, over `-serial`, and with `--ascii`.
- **Real hardware**, before a release: one UEFI and one BIOS machine.

`tests/qemu/config_test.py` installs the dkde ISO in QEMU with an answers file
covering services, SSH, network, NTP, firewall, SELinux mode, timezone and
domain, checks the new system from the live session, runs `--chroot-run`,
then boots the installed disk (on AHCI: the kernel has no initrd and no
virtio-blk) and checks sshd's effective config and the running services.
SELinux labelling, a working repository disc and WiFi are not covered.

## 9. Code conventions and documentation

As in dklilo and dkde: `zig fmt`; the Zig style guide (`TitleCase` types,
`camelCase` functions, `snake_case` variables and fields); no global
mutable state; every allocation owned and freed; errors as error unions,
shown to the user only in `ui`. Every file starts with a `//!` comment
saying what it does and which section of this spec it implements; every
`pub` declaration has a `///` comment.

## 10. Repository layout

```
build.zig
build.zig.zon
SPEC.md
src/
  main.zig        command line, then ui or answers
  probe.zig
  answers.zig
  plan.zig
  files.zig
  execute.zig
  ui/             screens (and the terminal layer, if not libvaxis)
tests/
  probes/         recorded probe data from real machines
  qemu/           unattended install and boot scripts
```

## 11. Milestones

Each milestone is merged only when its acceptance criteria pass.

### I0 — Probe and plan

- `probe`, `answers` from a file, `plan`, `files`, `--dry-run`. No UI, no
  execution.
- **Done when:** `--dry-run --answers` prints a correct plan for every
  recorded probe in `tests/probes/`, and the unit tests pass.

### I1 — Screens

- Every screen from 5.1 to 5.5, ending in `--dry-run` output.
- **Done when:** the screens work at 80×24 on the kernel console, over
  serial, and with `--ascii`, and Esc goes back from every screen.

### I2 — Install on UEFI

- `execute`, 5.6 and 5.7, automatic layout, UEFI.
- **Done when:** the unattended QEMU test installs and boots with OVMF, the
  untouched-disk check passes, and a failure injected at each step stops
  cleanly with the log intact.

### I3 — Install on BIOS

- `dklilo install-bios` path.
- **Done when:** the same disk boots with SeaBIOS too, and a disk installed
  on one firmware type boots on the other after the matching `dklilo
  install-*` is run.

### I4 — Manual and existing partitions

- 5.3.2 and 5.3.3.
- **Done when:** installs onto partitions made in `cfdisk`, and onto a disk
  partitioned beforehand with `fdisk` (GPT and MBR, including one with the
  ESP left as the wrong type), all boot; and an existing ESP's other
  bootloaders are untouched.

### I5 — Real hardware

- **Done when:** installed and booted on one real UEFI machine and one
  real BIOS machine.

## 12. Open questions

1. ~~libvaxis on Zig 0.17.0, or our own terminal layer~~ (4.1): decided, our own.
2. Writing `live/rootfs.size` in the ISO build (5.2.1).
3. ~~Where `lfs-dinit` reads the console keymap from~~ (5.6, step 5): it doesn't; the installer adds a `keymap` service. Untested on a booted system.
4. Offer "lock root, use sudo only" (5.4).
5. Repository: its own repository, or inside the DKRescue build repository.
6. `dklilo install-bios` has no `--check` option. Add one to dklilo that
   reports whether stage 2 fits without writing, so the installer can test
   it before formatting (5.3.3).
