//! Text generators for everything the installer writes: `fstab`, `hosts`,
//! `dklilo.conf`, sudoers and the `sfdisk` script. Pure: text in, text out.
//! Implements SPEC.md 5.3.1, 5.6 (steps 4, 5, 7, 8) and 6.1.

const std = @import("std");
const fs_mod = @import("fs.zig");
const Allocator = std.mem.Allocator;

/// GPT partition type GUIDs (lowercase, as `lsblk` prints them).
pub const guid_bios_boot = "21686148-6449-6e6f-744e-656564454649";
pub const guid_esp = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b";
pub const guid_linux = "0fc63daf-8483-4772-8e79-3d69d8477de4";

/// Identifiers chosen by the caller (random in production, fixed in tests)
/// so that the plan can name UUIDs before any filesystem exists.
pub const Ids = struct {
    /// ext4 UUID for a freshly formatted root.
    root_fs_uuid: []const u8,
    /// FAT volume id, 8 uppercase hex digits, for a freshly formatted ESP.
    esp_vol_id: []const u8,
    /// GPT PARTUUIDs for the automatic layout.
    root_partuuid: []const u8,
    esp_partuuid: []const u8,
    bios_partuuid: []const u8,
};

/// The pseudo-filesystem lines appended to every `fstab`. A mount point comes after the one it is under
/// (`/dev` before `/dev/pts`), as `findmnt --verify` checks.
/// OPEN: should be read from the base system's own fstab (SPEC.md 5.6.4).
pub const base_fstab =
    \\proc      /proc           proc      nosuid,noexec,nodev        0 0
    \\sysfs     /sys            sysfs     nosuid,noexec,nodev        0 0
    \\devtmpfs  /dev            devtmpfs  mode=0755,nosuid           0 0
    \\devpts    /dev/pts        devpts    gid=5,mode=620             0 0
    \\tmpfs     /run            tmpfs     defaults                   0 0
    \\cgroup2   /sys/fs/cgroup  cgroup2   nosuid,noexec,nodev        0 0
    \\
;

/// Converts a FAT volume id ("ABCD1234") to the UUID form blkid reports
/// ("ABCD-1234"). Caller owns the result.
pub fn volIdToUuid(arena: Allocator, vol_id: []const u8) ![]u8 {
    std.debug.assert(vol_id.len == 8);
    return std.fmt.allocPrint(arena, "{s}-{s}", .{ vol_id[0..4], vol_id[4..8] });
}

/// `/etc/fstab` with an ext4 root. `esp_uuid` is null when there is no ESP to mount.
pub fn fstab(arena: Allocator, root_uuid: []const u8, esp_uuid: ?[]const u8) ![]u8 {
    return fstabFor(arena, .ext4, root_uuid, esp_uuid);
}

/// `/etc/fstab` for a root filesystem of type `root_fs` (SPEC.md 5.3.4): its type, its
/// mount options, and the fsck pass (0 for btrfs, XFS and ZFS, which have no boot-time fsck).
pub fn fstabFor(arena: Allocator, root_fs: fs_mod.Fs, root_uuid: []const u8, esp_uuid: ?[]const u8) ![]u8 {
    return fstabAt(arena, root_fs, root_uuid, esp_uuid, "/boot/efi");
}

/// As `fstabFor`, with the ESP mounted at `esp_at` (`/boot/efi`; `/boot` for systemd-boot).
pub fn fstabAt(arena: Allocator, root_fs: fs_mod.Fs, root_uuid: []const u8, esp_uuid: ?[]const u8, esp_at: []const u8) ![]u8 {
    return fstabWith(arena, root_fs, root_uuid, null, &.{}, esp_uuid, esp_at);
}

/// An fstab line for a partition besides the root and the ESP.
pub const FstabEntry = struct {
    uuid: []const u8,
    at: []const u8,
    fstype: []const u8,
    options: []const u8,
    /// The fsck pass (0: not checked).
    pass: u8,
};

/// The whole fstab. `extra` is in mounting order (`mount -a` goes line by line, so a parent is
/// first); the ESP follows it, since /boot/efi is inside a separate /boot.
pub fn fstabWith(arena: Allocator, root_fs: fs_mod.Fs, root_uuid: []const u8, root_options: ?[]const u8, extra: []const FstabEntry, esp_uuid: ?[]const u8, esp_at: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const fi = fs_mod.info(root_fs);
    // A ZFS root is named on the kernel command line and mounted by the initramfs: no line.
    if (root_fs != .zfs) try out.appendSlice(arena, try std.fmt.allocPrint(arena, "UUID={s}  /          {s}  {s}    {d} {d}\n", .{ root_uuid, fi.fstab_type, root_options orelse fi.fstab_options, fi.fsck_pass, fi.fsck_pass }));
    for (extra) |e| {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "UUID={s}  {s}  {s}  {s}  0 {d}\n", .{ e.uuid, e.at, e.fstype, e.options, e.pass }));
    }
    if (esp_uuid) |u| {
        const esp = try std.fmt.allocPrint(arena, "UUID={s}  {s}  vfat  umask=0077  0 2\n", .{ u, esp_at });
        try out.appendSlice(arena, esp);
    }
    try out.appendSlice(arena, "\n");
    try out.appendSlice(arena, base_fstab);
    return out.items;
}

/// `/etc/default/grub.d/50-dkrescue-install.cfg`: the root is given as `root=PARTUUID=` (which boots with
/// or without an initramfs; `update-grub` adds `initrd.img-*` itself) and `rootwait` for slow disks.
pub const grub_dropin =
    \\# Written by dkrescue-install. The kernel is given root=PARTUUID=..., which it resolves with or
    \\# without an initramfs, and waits (rootwait) for a slow or USB disk to appear.
    \\GRUB_DISABLE_LINUX_UUID=true
    \\GRUB_DISABLE_LINUX_PARTUUID=false
    \\GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX rootwait"
    \\# Let update-grub run os-prober, which adds other installed systems to the menu.
    \\GRUB_DISABLE_OS_PROBER=false
    \\
;

/// `/etc/default/systemd-boot`: `gen-systemd-boot` writes root=UUID=...; a later root= on the
/// command line wins, so the PARTUUID given here (which works with or without an initramfs) is used.
pub fn systemdBootDefaults(arena: Allocator, root_partuuid: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\# Written by dkrescue-install. root=PARTUUID works with or without an initramfs;
        \\# the last root= on the command line is the one used.
        \\SD_BOOT_CMDLINE="root=PARTUUID={s} rootwait quiet"
        \\
    , .{root_partuuid});
}

/// `/etc/hostname`.
pub fn hostnameFile(arena: Allocator, hostname: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena, "{s}\n", .{hostname});
}

/// `/etc/hosts`.
pub fn hosts(arena: Allocator, hostname: []const u8, domain: ?[]const u8) ![]u8 {
    if (domain) |d| return std.fmt.allocPrint(
        arena,
        "127.0.0.1  localhost\n127.0.1.1  {s}.{s} {s}\n::1        localhost\n",
        .{ hostname, d, hostname },
    );
    return std.fmt.allocPrint(
        arena,
        "127.0.0.1  localhost\n127.0.1.1  {s}\n::1        localhost\n",
        .{hostname},
    );
}

/// `/etc/sudoers.d/00-wheel`.
pub const sudoers_wheel = "%wheel ALL=(ALL:ALL) ALL\n";

/// kbd's Ctrl+AltGr+F1..F12 console switch (kbd r15). Loaded after the layout, which it only adds to; safe
/// for AltGr layouts, unlike ralt-is-alt.map. The service names it only when it is on the system.
pub const fn_map = "/usr/share/keymaps/fenriros/ctrl-altgr-fn.map";

/// `/etc/dinit.d/keymap`: loads the console keymap at boot. lfs-dinit
/// (dkrescue-12.3) loads none itself, so the installer adds this service;
/// `boot.d/keymap` links to it. It is in `boot.d` (waits-for), so a failure
/// here never stops the boot.
pub fn keymapService(arena: Allocator, keymap: []const u8, with_fn_map: bool) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\# Loads the console keymap chosen at install time (dkrescue-install).
        \\
        \\type = scripted
        \\command = /usr/bin/loadkeys -q {s}{s}
        \\restart = false
        \\
        \\depends-on: rcboot
        \\
    , .{ keymap, if (with_fn_map) " " ++ fn_map else "" });
}

/// CPU microcode (the cpu-microcode package, x86_64), early-loaded ahead of any other initrd.
pub const microcode_img = "/boot/microcode.img";

/// What the installed system is called in the boot menu.
pub const product_name = "FenrirOS";

/// What goes into `/boot/dklilo.conf`.
pub const Boot = struct {
    /// The kernel's file name under `/boot`.
    kernel: []const u8,
    /// The value of `root =`: `PARTUUID=...`, or the opened mapper of an encrypted root.
    root: []const u8,
    /// Kernel arguments every entry needs to find the root, each with a leading space.
    root_args: []const u8 = "",
    /// /boot is its own partition. Paths are relative to the filesystem the file is on, so there the files are at
    /// the top.
    separate_boot: bool = false,
    /// Add an entry that starts Windows. dklilo finds it itself.
    windows: bool = false,
    microcode: bool = false,
    /// File name of the kernel's initramfs under `/boot` (`initrd.img-X`), when it has one.
    initrd: ?[]const u8 = null,
    /// Add an entry that boots permissive, for a system that does not come up enforcing.
    selinux: bool = false,
    /// Add an entry that stops at a text login (the image's `text-boot` service).
    text_login: bool = false,
};

/// `/boot/dklilo.conf`, in dklilo's syntax (docs/dklilo.conf.5.md): `image`
/// starts an entry, `label`, `root` and `append` belong to it.
pub fn dkliloConf(arena: Allocator, b: Boot) ![]u8 {
    const dir: []const u8 = if (b.separate_boot) "" else "/boot";
    var initrds: []const u8 = if (b.microcode) try std.fmt.allocPrint(arena, "    initrd = {s}/{s}\n", .{ dir, std.fs.path.basename(microcode_img) }) else "";
    if (b.initrd) |i| initrds = try std.fmt.allocPrint(arena, "{s}    initrd = {s}/{s}\n", .{ initrds, dir, i });

    const Entry = struct { suffix: []const u8, mode: []const u8, on: bool };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "timeout = 50\ndefault = " ++ product_name ++ "\n");
    for ([_]Entry{
        // The default entry ends in `quiet`: the splash step looks for that.
        .{ .suffix = "", .mode = "quiet", .on = true },
        .{ .suffix = " (safe mode)", .mode = "nomodeset", .on = true },
        .{ .suffix = " (SELinux permissive)", .mode = "enforcing=0", .on = b.selinux },
        .{ .suffix = " (text login)", .mode = "nosplash fenriros.text", .on = b.text_login },
    }) |e| {
        if (!e.on) continue;
        try out.appendSlice(arena, try std.fmt.allocPrint(arena,
            \\
            \\image = {s}/{s}
            \\    label = {s}{s}
            \\    root = {s}
            \\{s}    append = "ro rootwait{s} {s}"
            \\
        , .{ dir, b.kernel, product_name, e.suffix, b.root, initrds, b.root_args, e.mode }));
    }
    if (b.windows) try out.appendSlice(arena, "\nother = windows\n    label = Windows\n");
    return out.items;
}

/// The `sfdisk` script for the automatic layout (SPEC.md 5.3.1). `esp_mib`: `probe.autoEspMiB`.
pub fn sfdiskScript(arena: Allocator, ids: Ids, esp_mib: u64) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\label: gpt
        \\first-lba: 2048
        \\
        \\size=1MiB, type={s}, uuid={s}
        \\size={d}MiB, type={s}, uuid={s}
        \\type={s}, uuid={s}
        \\
    , .{
        guid_bios_boot,    ids.bios_partuuid,
        esp_mib,           guid_esp,
        ids.esp_partuuid,  guid_linux,
        ids.root_partuuid,
    });
}

/// The partition type OpenZFS uses ("Solaris root").
pub const guid_zfs = "6a85cf4d-1dd2-11b2-99a6-080020736631";

/// The automatic layout for an encrypted or ZFS root: as `sfdiskScript`, with an ext4 /boot before the root.
pub fn sfdiskScriptWithBoot(arena: Allocator, ids: Ids, esp_mib: u64, boot_partuuid: []const u8, root_type: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\label: gpt
        \\first-lba: 2048
        \\
        \\size=1MiB, type={s}, uuid={s}
        \\size={d}MiB, type={s}, uuid={s}
        \\size=2GiB, type={s}, uuid={s}
        \\type={s}, uuid={s}
        \\
    , .{
        guid_bios_boot,    ids.bios_partuuid,
        esp_mib,           guid_esp,
        ids.esp_partuuid,  guid_linux,
        boot_partuuid,     root_type,
        ids.root_partuuid,
    });
}

/// Path of partition `n` of disk `name` under /dev ("nvme0n1" -> "p2").
pub fn partitionPath(arena: Allocator, disk_name: []const u8, n: u32) ![]u8 {
    const sep: []const u8 = if (disk_name.len > 0 and std.ascii.isDigit(disk_name[disk_name.len - 1])) "p" else "";
    return std.fmt.allocPrint(arena, "/dev/{s}{s}{d}", .{ disk_name, sep, n });
}

test "fstab has root, esp and base lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try fstab(a, "r-uuid", "ABCD-1234");
    try std.testing.expect(std.mem.startsWith(u8, s, "UUID=r-uuid  /          ext4"));
    try std.testing.expect(std.mem.indexOf(u8, s, "UUID=ABCD-1234  /boot/efi  vfat  umask=0077") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "cgroup2") != null);
    const no_esp = try fstab(a, "r", null);
    try std.testing.expect(std.mem.indexOf(u8, no_esp, "/boot/efi") == null);
}

test "sfdisk script and partition paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ids: Ids = .{
        .root_fs_uuid = "x",
        .esp_vol_id = "AAAABBBB",
        .root_partuuid = "r",
        .esp_partuuid = "e",
        .bios_partuuid = "b",
    };
    const s = try sfdiskScript(a, ids, 512);
    try std.testing.expect(std.mem.indexOf(u8, s, "size=512MiB, type=" ++ guid_esp) != null);
    try std.testing.expect(std.mem.indexOf(u8, try sfdiskScript(a, ids, 1024), "size=1024MiB, type=" ++ guid_esp) != null);
    const wb = try sfdiskScriptWithBoot(a, ids, 1024, "bt", guid_zfs);
    try std.testing.expect(std.mem.indexOf(u8, wb, "size=1024MiB, type=" ++ guid_esp ++ ", uuid=e\nsize=2GiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, try sfdiskScriptWithBoot(a, ids, 512, "bt", guid_zfs), "size=512MiB, type=" ++ guid_esp) != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "label: gpt") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "size=1MiB, type=21686148-6449-6e6f-744e-656564454649, uuid=b") != null);
    try std.testing.expectEqualStrings("/dev/nvme0n1p3", try partitionPath(a, "nvme0n1", 3));
    try std.testing.expectEqualStrings("/dev/sda3", try partitionPath(a, "sda", 3));
}

test "keymap service" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try keymapService(arena.allocator(), "de", false);
    try std.testing.expect(std.mem.indexOf(u8, t, "command = /usr/bin/loadkeys -q de\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "depends-on: rcboot") != null);
    const m = try keymapService(arena.allocator(), "de", true);
    try std.testing.expect(std.mem.indexOf(u8, m, "command = /usr/bin/loadkeys -q de /usr/share/keymaps/fenriros/ctrl-altgr-fn.map\n") != null);
}

test "dklilo.conf: an image with SELinux gets a permissive entry" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const s = try dkliloConf(st.allocator(), .{ .kernel = "k", .root = "PARTUUID=abc", .windows = true, .microcode = true, .initrd = "initrd.img-k", .selinux = true });
    try std.testing.expect(std.mem.indexOf(u8, s, "    label = FenrirOS (SELinux permissive)\n    root = PARTUUID=abc\n    initrd = /boot/microcode.img\n    initrd = /boot/initrd.img-k\n    append = \"ro rootwait enforcing=0\"\n\nother = windows\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "default = FenrirOS\n") != null);
}

test "dklilo.conf: encrypted root, separate /boot and a text login entry" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const s = try dkliloConf(st.allocator(), .{ .kernel = "k", .root = "/dev/mapper/luks-u", .root_args = " rd.luks.uuid=u", .separate_boot = true, .microcode = true, .initrd = "initrd.img-k", .text_login = true });
    try std.testing.expect(std.mem.indexOf(u8, s, "image = /k\n    label = FenrirOS\n    root = /dev/mapper/luks-u\n    initrd = /microcode.img\n    initrd = /initrd.img-k\n    append = \"ro rootwait rd.luks.uuid=u quiet\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "label = FenrirOS (text login)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "append = \"ro rootwait rd.luks.uuid=u nosplash fenriros.text\"") != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, s, "rd.luks.uuid=u"));
}

test "dklilo.conf" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const s = try dkliloConf(arena_state.allocator(), .{ .kernel = "vmlinuz-6.12", .root = "PARTUUID=abc" });
    try std.testing.expect(std.mem.indexOf(u8, s, "other") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "default = FenrirOS\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "label = FenrirOS (safe mode)") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "label = dkrescue") == null);
    const mc = try dkliloConf(arena_state.allocator(), .{ .kernel = "k", .root = "PARTUUID=abc", .microcode = true, .initrd = "initrd.img-k" });
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, mc, "    initrd = /boot/microcode.img\n"));
    try std.testing.expect(std.mem.indexOf(u8, s, "initrd") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, mc, "    initrd = /boot/initrd.img-k\n"));
    try std.testing.expect(std.mem.indexOf(u8, mc, "microcode.img\n    initrd = /boot/initrd.img-k") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "ro rootwait "));
    try std.testing.expect(std.mem.endsWith(u8, try dkliloConf(arena_state.allocator(), .{ .kernel = "k", .root = "PARTUUID=abc", .windows = true }), "\"ro rootwait nomodeset\"\n\nother = windows\n    label = Windows\n"));
    try std.testing.expect(std.mem.indexOf(u8, s, "image = /boot/vmlinuz-6.12") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "root = PARTUUID=abc") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "nomodeset") != null);
}

pub fn uuidFromBytes(arena: Allocator, b: *const [16]u8) ![]u8 {
    var x = b.*;
    x[6] = (x[6] & 0x0f) | 0x40;
    x[8] = (x[8] & 0x3f) | 0x80;
    return std.fmt.allocPrint(arena, "{x}-{x}-{x}-{x}-{x}", .{
        x[0..4], x[4..6], x[6..8], x[8..10], x[10..16],
    });
}

/// Number of random bytes `idsFromBytes` needs.
pub const ids_entropy = 68;

/// Builds `Ids` from random bytes (UUID version 4 each), so the caller owns
/// the source of randomness and tests can use fixed bytes.
pub fn idsFromBytes(arena: Allocator, bytes: *const [ids_entropy]u8) !Ids {
    return .{
        .root_fs_uuid = try uuidFromBytes(arena, bytes[0..16]),
        .root_partuuid = try uuidFromBytes(arena, bytes[16..32]),
        .esp_partuuid = try uuidFromBytes(arena, bytes[32..48]),
        .bios_partuuid = try uuidFromBytes(arena, bytes[48..64]),
        .esp_vol_id = try std.fmt.allocPrint(arena, "{X}", .{bytes[64..68]}),
    };
}

test "idsFromBytes makes v4 UUIDs and an 8-digit volume id" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const bytes: [ids_entropy]u8 = @splat(0xAB);
    const ids = try idsFromBytes(st.allocator(), &bytes);
    try std.testing.expectEqualStrings("abababab-abab-4bab-abab-abababababab", ids.root_fs_uuid);
    try std.testing.expectEqualStrings("ABABABAB", ids.esp_vol_id);
}

test "fstab for each root filesystem" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const e = try fstabFor(a, .ext4, "r", "ABCD-1234");
    try std.testing.expect(std.mem.indexOf(u8, e, "UUID=r  /          ext4  defaults    1 1\n") != null);
    const b = try fstabFor(a, .btrfs, "r", null);
    try std.testing.expect(std.mem.indexOf(u8, b, "UUID=r  /          btrfs  defaults,noatime    0 0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, b, "/boot/efi") == null);
    const e2 = try fstabFor(a, .ext2, "r", null);
    try std.testing.expect(std.mem.indexOf(u8, e2, "ext2  defaults    1 1") != null);
}

test "base_fstab: a mount point comes after the one it is under" {
    var seen: [16][]const u8 = undefined;
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, base_fstab, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next();
        const dir = fields.next().?;
        // nothing earlier may lie under this one (/dev/pts before /dev)
        for (seen[0..n]) |earlier| {
            const under = earlier.len > dir.len and std.mem.startsWith(u8, earlier, dir) and earlier[dir.len] == '/';
            try std.testing.expect(!under);
        }
        seen[n] = dir;
        n += 1;
    }
}
