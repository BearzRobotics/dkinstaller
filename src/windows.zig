//! Finding Windows before anything is changed, and what an install would destroy of it. Pure.
//!
//! It errs towards protecting: every NTFS, ReFS or BitLocker volume counts, because telling a
//! Windows system from a data disk would mean mounting it. A Microsoft reserved partition alone
//! does not count: Windows also makes one on disks that only hold data.

const std = @import("std");
const probe_mod = @import("probe.zig");
const answers_mod = @import("answers.zig");
const Partition = probe_mod.Partition;
const Allocator = std.mem.Allocator;

pub const Sign = enum {
    boot_manager,
    bitlocker,
    ntfs,
    refs,
    recovery,
    dynamic,

    pub fn text(self: Sign) []const u8 {
        return switch (self) {
            .boot_manager => "Windows Boot Manager",
            .bitlocker => "BitLocker",
            .ntfs => "NTFS",
            .refs => "ReFS",
            .recovery => "Windows recovery",
            .dynamic => "Windows dynamic disk",
        };
    }
};

fn fsSign(fstype: ?[]const u8) ?Sign {
    const f = fstype orelse return null;
    if (std.ascii.eqlIgnoreCase(f, "bitlocker")) return .bitlocker;
    if (std.ascii.eqlIgnoreCase(f, "ntfs")) return .ntfs;
    if (std.ascii.eqlIgnoreCase(f, "refs")) return .refs;
    return null;
}

const recovery_types = [_][]const u8{ "de94bba4-06d1-4d40-a16a-bfd50179d6ac", "0x27" };
const dynamic_types = [_][]const u8{ "5808c8aa-7e8f-42e0-85d2-e1e90434cfb3", "af9b60a0-1431-4f62-bc68-3311714a69ad", "0x42" };

/// Why `part` is taken to be Windows's, or null.
pub fn partitionSign(part: Partition) ?Sign {
    if (part.has_windows_loader orelse false) return .boot_manager;
    if (fsSign(part.fstype)) |s| return s;
    const t = part.parttype orelse return null;
    for (recovery_types) |x| if (std.ascii.eqlIgnoreCase(t, x)) return .recovery;
    for (dynamic_types) |x| if (std.ascii.eqlIgnoreCase(t, x)) return .dynamic;
    return null;
}

/// A Microsoft reserved partition: no filesystem, but not ours to write over.
pub fn isReserved(part: Partition) bool {
    const t = part.parttype orelse return false;
    return std.ascii.eqlIgnoreCase(t, "e3c9e316-0b5c-4db8-817d-f92df00215ae");
}

fn describe(arena: Allocator, path: []const u8, sign: Sign) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ path, sign.text() });
}

/// What of Windows's is on `disk`, one entry per partition.
pub fn onDisk(arena: Allocator, disk: probe_mod.Disk) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (fsSign(disk.fstype)) |s| try out.append(arena, try describe(arena, disk.path, s));
    for (disk.partitions) |part| if (partitionSign(part)) |s| try out.append(arena, try describe(arena, part.path, s));
    return out.items;
}

/// What of Windows's an install with these answers would erase or format.
pub fn atRisk(arena: Allocator, p: probe_mod.Probe, a: answers_mod.Answers) Allocator.Error![]const []const u8 {
    const disk = p.findDisk(a.disk) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var formatted: std.ArrayList([]const u8) = .empty;
    switch (a.partitioning) {
        .auto => try out.appendSlice(arena, try onDisk(arena, disk)),
        // Only the new partition is formatted.
        .@"free-space" => {},
        .existing => {
            if (a.format_root) if (a.root) |r| try formatted.append(arena, r);
            if (a.format_esp) if (a.esp) |e| try formatted.append(arena, e);
        },
    }
    // Other drives can be formatted for a mount point, whatever the layout.
    for (a.mounts) |m| if (m.format and !(a.partitioning == .auto and disk.findPartition(m.device) != null))
        try formatted.append(arena, m.device);

    for (formatted.items) |name| for (p.disks) |d| {
        // A drive with no partitions, formatted whole.
        if (d.whole()) |w| if (std.mem.eql(u8, w.name, name) or std.mem.eql(u8, w.path, name)) try out.appendSlice(arena, try onDisk(arena, d));
        const part = d.findPartition(name) orelse continue;
        if (partitionSign(part)) |s| try out.append(arena, try describe(arena, part.path, s));
    };
    return out.items;
}

/// On a BIOS install over chosen partitions: what of Windows's stays on the disk that gets the
/// boot loader, whose startup code there is then replaced. `p.firmware` is what is installed
/// for. (A whole-disk install destroys it all, which `atRisk` covers.)
pub fn bootCodeAtRisk(arena: Allocator, p: probe_mod.Probe, a: answers_mod.Answers) Allocator.Error![]const []const u8 {
    if (p.firmware != .bios or a.partitioning != .existing) return &.{};
    const disk = p.findDisk(a.disk) orelse return &.{};
    const lost = try atRisk(arena, p, a);
    var out: std.ArrayList([]const u8) = .empty;
    next: for (try onDisk(arena, disk)) |found| {
        for (lost) |l| if (std.mem.eql(u8, l, found)) continue :next;
        try out.append(arena, found);
    }
    return out.items;
}

fn isLost(lost: []const []const u8, path: []const u8) bool {
    for (lost) |l| if (std.mem.startsWith(u8, l, path) and l.len > path.len and l[path.len] == ' ') return true;
    return false;
}

/// Whether dklilo's menu should offer Windows (`other = windows`): a Windows it can start
/// stays on the computer. UEFI: Windows Boot Manager on any disk. BIOS: dklilo looks only on
/// its own disk, for an NTFS boot sector, which a UEFI Windows has too but can't be started
/// that way, so only an MBR disk without a UEFI loader counts. `lost` is from `atRisk`.
pub fn startable(p: probe_mod.Probe, target: probe_mod.Disk, lost: []const []const u8) bool {
    switch (p.firmware) {
        .uefi => for (p.disks) |d| {
            if (p.holdsLiveMedium(d)) continue;
            for (d.partitions) |part| if ((part.has_windows_loader orelse false) and !isLost(lost, part.path)) return true;
        },
        .bios => {
            if (!std.mem.eql(u8, target.table orelse "", "dos")) return false;
            for (target.partitions) |part| if (part.has_windows_loader orelse false) return false;
            for (target.partitions) |part| if (fsSign(part.fstype) == .ntfs and !isLost(lost, part.path)) return true;
        },
    }
    return false;
}

/// What to know when Windows stays on the computer and this system is installed besides it.
pub const keep_advice = [_][]const u8{
    "If Windows is installed on this computer, do these in Windows.",
    "",
    "Fast Startup (before installing):",
    "- Turn it off: Control Panel, Power Options, \"Choose what the power",
    "  buttons do\", \"Change settings that are currently unavailable\",",
    "  clear \"Turn on fast startup\", save.",
    "- Then use Shut down, not Sleep or Hibernate. With Fast Startup or",
    "  hibernation, Windows leaves disks in use: changing them from another",
    "  system can lose data.",
    "",
    "Clock:",
    "- Windows keeps the computer's clock in local time; Linux usually uses",
    "  UTC. If the time is wrong after switching systems, set Windows to UTC.",
    "  In a Command Prompt run as administrator (one line):",
    "  reg add HKLM\\SYSTEM\\CurrentControlSet\\Control\\TimeZoneInformation",
    "  /v RealTimeIsUniversal /t REG_DWORD /d 1 /f",
    "  Then restart Windows and let it set the time again.",
    "",
    "BitLocker and backups:",
    "- Changing how the computer boots can make BitLocker ask for its",
    "  recovery key. Save the key somewhere else, and back up your files.",
    "",
    "Starting Windows (this system's boot menu may not list it):",
    "- UEFI: pick \"Windows Boot Manager\" in the firmware's boot menu.",
    "  It needs the Windows files on the EFI System Partition.",
    "- BIOS (legacy): that menu usually only picks a disk. Installing to",
    "  the disk Windows starts from replaces its startup code there.",
};

/// What of Windows's is on the machine's disks and is not in `lost`.
pub fn kept(arena: Allocator, p: probe_mod.Probe, lost: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (p.disks) |d| {
        if (p.holdsLiveMedium(d)) continue;
        next: for (try onDisk(arena, d)) |found| {
            for (lost) |l| if (std.mem.eql(u8, l, found)) continue :next;
            try out.append(arena, found);
        }
    }
    return out.items;
}

/// The `SecureBoot` EFI variable as efivarfs gives it: four bytes of attributes, then the value.
pub fn secureBootValue(bytes: []const u8) ?bool {
    if (bytes.len != 5 or bytes[4] > 1) return null;
    return bytes[4] == 1;
}

test "what counts as Windows" {
    const base: Partition = .{ .name = "sda1", .path = "/dev/sda1", .number = 1, .size = 1 };
    var q = base;
    try std.testing.expect(partitionSign(q) == null);
    q.fstype = "BitLocker";
    try std.testing.expectEqual(@as(?Sign, .bitlocker), partitionSign(q));
    q.fstype = "ntfs";
    try std.testing.expectEqual(@as(?Sign, .ntfs), partitionSign(q));
    q = base;
    q.fstype = "vfat";
    try std.testing.expect(partitionSign(q) == null);
    q.has_windows_loader = true;
    try std.testing.expectEqual(@as(?Sign, .boot_manager), partitionSign(q));
    q = base;
    q.parttype = "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC";
    try std.testing.expectEqual(@as(?Sign, .recovery), partitionSign(q));
    // Microsoft reserved alone: also made on data disks.
    q.parttype = "e3c9e316-0b5c-4db8-817d-f92df00215ae";
    try std.testing.expect(partitionSign(q) == null);
}

test "the SecureBoot variable" {
    try std.testing.expectEqual(@as(?bool, true), secureBootValue(&.{ 6, 0, 0, 0, 1 }));
    try std.testing.expectEqual(@as(?bool, false), secureBootValue(&.{ 6, 0, 0, 0, 0 }));
    try std.testing.expect(secureBootValue(&.{ 6, 0, 0, 0 }) == null);
    try std.testing.expect(secureBootValue("") == null);
}
