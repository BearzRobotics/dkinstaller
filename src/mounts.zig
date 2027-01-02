//! Extra mount points (SPEC.md 5.3.5): partitions on any disk that the
//! new system mounts from its fstab. The rules here are shared by the answers file, the screens
//! and the planner. Pure.

const std = @import("std");
const fs_mod = @import("fs.zig");

/// One extra mount the user asked for.
pub const Mount = struct {
    /// Partition, by kernel name or device path; it may be on any disk.
    device: []const u8,
    /// Where the new system mounts it, e.g. "/home"; or `swap` (existing partitions only).
    at: []const u8,
    /// Off: the partition and what is on it are kept. For swap: `mkswap`, else its swap signature is kept.
    format: bool = false,
    /// The new filesystem, when formatting.
    fs: fs_mod.Fs = .ext4,
    /// The fstab options; null: `defaultOptions` of the mount point.
    options: ?[]const u8 = null,
};

/// The `at` of a partition used as swap space: not mounted, one fstab line `none swap`.
pub const swap = "swap";

pub fn isSwap(at: []const u8) bool {
    return std.mem.eql(u8, at, swap);
}

/// The partition type a partitioning tool gives "Linux swap" (GPT, then MBR as lsblk writes it). It says what the
/// partition was made for, not that it holds a swap signature (cfdisk writes none).
pub fn isSwapType(parttype: ?[]const u8) bool {
    const t = parttype orelse return false;
    return std.ascii.eqlIgnoreCase(t, "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f") or std.ascii.eqlIgnoreCase(t, "0x82");
}

/// Why `at` can be neither a mount point nor `swap`, or null.
pub fn atError(at: []const u8) ?[]const u8 {
    if (isSwap(at)) return null;
    return pathError(at);
}

/// Directories the installed system needs before it mounts what is in fstab (it has no initramfs).
const needed_early = [_][]const u8{ "/etc", "/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64" };
/// Directories that are not on any disk.
const not_on_disk = [_][]const u8{ "/proc", "/sys", "/dev", "/run", "/var/run", "/var/lock" };
/// Directories the installer fills (or the new system must find empty), so they are formatted.
const filled_by_install = [_][]const u8{ "/boot", "/var", "/opt", "/root" };

/// Directories the system can't do without: a boot should stop if one is missing.
const system_mounts = [_][]const u8{ "/boot", "/var", "/opt", "/root", "/home", "/tmp" };

/// The fstab options when none are typed. noatime spares a write on every read; a data drive also
/// gets nofail, so the system still starts when it is unplugged or broken.
pub fn defaultOptions(at: []const u8, fstype: []const u8) []const u8 {
    // NTFS has no Linux owners: the files are given to the first user (1000).
    if (isNtfs(fstype)) return "defaults,noatime,nofail,uid=1000,umask=022";
    for (system_mounts) |d| if (within(at, d)) return "defaults,noatime";
    return "defaults,noatime,nofail";
}

pub fn isNtfs(fstype: []const u8) bool {
    return std.mem.eql(u8, fstype, "ntfs");
}

/// Whether the system needs what is mounted there (so no FAT-like or optional filesystem).
pub fn systemMount(at: []const u8) bool {
    for (system_mounts) |d| if (within(at, d)) return true;
    return false;
}

test "default options: only a data drive may be missing at boot" {
    for ([_][]const u8{ "/home", "/var/log", "/boot", "/tmp" }) |p| try std.testing.expectEqualStrings("defaults,noatime", defaultOptions(p, "ext4"));
    for ([_][]const u8{ "/data", "/mnt/media", "/srv", "/homework" }) |p| try std.testing.expectEqualStrings("defaults,noatime,nofail", defaultOptions(p, "ext4"));
}

/// Whether `path` is `dir` or inside it.
pub fn within(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Why `at` can't be a mount point, or null.
pub fn pathError(at: []const u8) ?[]const u8 {
    if (at.len < 2 or at.len > 200 or at[0] != '/') return "A mount point is a directory path starting with /, for example /home. (/ is the root partition.)";
    // Nothing that needs quoting in fstab or could leave the new system's tree.
    for (at) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "/._-", c) == null) return "Only letters, digits and / . _ - can be used in a mount point.";
    var parts = std.mem.splitScalar(u8, at[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return "No empty, . or .. parts, and no / at the end.";
    }
    for (needed_early) |d| if (within(at, d)) return "This directory must stay on the root partition: the system needs it before it can mount other partitions.";
    for (not_on_disk) |d| if (within(at, d)) return "This directory is not kept on a disk.";
    if (within(at, "/boot") and !std.mem.eql(u8, at, "/boot")) return "Only /boot itself can be chosen here; the EFI System Partition has its own screen.";
    return null;
}

/// Why the fstab options can't be used, or null.
pub fn optionsError(options: []const u8) ?[]const u8 {
    const bad = "Options are a comma-separated list without spaces, for example defaults,noatime.";
    if (options.len == 0 or options.len > 200) return bad;
    for (options) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ",=._:+@%/-", c) == null) return bad;
    var it = std.mem.splitScalar(u8, options, ',');
    while (it.next()) |o| if (o.len == 0) return bad;
    return null;
}

pub fn hasOption(options: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, options, ',');
    while (it.next()) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

/// Whether a partition mounted at `at` may keep what is on it.
pub fn mayKeep(at: []const u8) bool {
    for (filled_by_install) |d| if (within(at, d)) return false;
    return true;
}

/// The filesystems a kept partition may hold.
pub fn keepableFs(fstype: []const u8) bool {
    for ([_][]const u8{ "ext2", "ext3", "ext4", "btrfs", "xfs", "vfat", "ntfs" }) |f| if (std.mem.eql(u8, f, fstype)) return true;
    return false;
}

/// Parents before what is mounted inside them.
pub fn before(_: void, a: Mount, b: Mount) bool {
    return std.mem.lessThan(u8, a.at, b.at);
}

// ---------------------------------------------------------------- tests

test "mount points: what is allowed" {
    for ([_][]const u8{ "/home", "/var", "/var/log", "/boot", "/srv/data", "/mnt/media_1", "/tmp", "/opt" }) |p| try std.testing.expect(pathError(p) == null);
    for ([_][]const u8{ "", "/", "home", "/home/", "//home", "/a/../etc", "/./x", "/my data", "/a\nb", "/etc", "/etc/x", "/usr", "/usr/local", "/lib64", "/proc", "/run/x", "/var/run", "/boot/efi", "/boot/x" }) |p| try std.testing.expect(pathError(p) != null);
    try std.testing.expect(pathError("/usrdata") == null);
}

test "swap: the word, and the partition types that mean it" {
    try std.testing.expect(atError("swap") == null and atError("/home") == null and atError("Swap") != null and atError("/swap") == null);
    try std.testing.expect(pathError("swap") != null);
    try std.testing.expect(isSwapType("0657FD6D-A4AB-43C4-84E5-0933C84B4F4F") and isSwapType("0x82"));
    try std.testing.expect(!isSwapType("0fc63daf-8483-4772-8e79-3d69d8477de4") and !isSwapType("0x83") and !isSwapType(null));
}

test "mount options and what may be kept" {
    try std.testing.expect(optionsError("defaults,noatime,nofail") == null);
    try std.testing.expect(optionsError("subvol=@home,compress=zstd:3") == null);
    for ([_][]const u8{ "", "a b", "a,,b", ",a", "a\n/dev/sda / x" }) |o| try std.testing.expect(optionsError(o) != null);
    try std.testing.expect(mayKeep("/home") and mayKeep("/srv") and mayKeep("/bootx"));
    try std.testing.expect(!mayKeep("/boot") and !mayKeep("/var/log") and !mayKeep("/opt"));
}
