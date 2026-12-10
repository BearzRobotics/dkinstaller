//! "Shrink Windows to make room" (SPEC.md 5.3.9): which NTFS partition can be made smaller, by how much, and what
//! the disk looks like afterwards. Pure: what `ntfs-3g.probe` and `ntfsresize --info` said is in the probe. The
//! steps themselves are the planner's: `ntfsresize` shrinks the filesystem, and only then `sfdisk` the partition.

const std = @import("std");
const Allocator = std.mem.Allocator;
const probe_mod = @import("probe.zig");
const Disk = probe_mod.Disk;
const Partition = probe_mod.Partition;
const Probe = probe_mod.Probe;

pub const MiB: u64 = 1024 * 1024;
pub const GiB: u64 = 1024 * MiB;

pub const candidate_tools = [_][]const u8{ "ntfsresize", "ntfs-3g.probe" };

/// Windows keeps at least this much beyond what `ntfsresize` says it could be cut to.
pub const windows_headroom: u64 = 4 * GiB;

pub const Shrunk = struct {
    /// The partition as it is now.
    part: Partition,
    /// Its new size, in bytes and in sectors. The start does not move.
    bytes: u64,
    sectors: u64,
    /// The disk as it will be: the partition smaller, and the space it gave up as the unused space.
    disk: Disk,
};

pub const Result = union(enum) { ok: Shrunk, refused: []const u8 };

/// Why this partition can't be shrunk at all, or null.
pub fn why(arena: Allocator, p: Probe, part: Partition) Allocator.Error!?[]const u8 {
    for (candidate_tools) |tool| {
        for (p.tools) |t| {
            if (std.mem.eql(u8, t, tool)) break;
        } else return try std.fmt.allocPrint(arena, "the live disc is missing {s} (package ntfs-3g)", .{tool});
    }
    if (part.ntfs_bytes == null) return try std.fmt.allocPrint(arena, "{s} does not hold NTFS (a BitLocker volume has to be decrypted in Windows first)", .{part.path});
    if (part.mounted) return try std.fmt.allocPrint(arena, "{s} is mounted or in use", .{part.path});
    if (part.ntfsCutShort()) return try std.fmt.allocPrint(arena, "{s} is already smaller than the filesystem on it", .{part.path});
    if (part.ntfs_problem) |problem| return try std.fmt.allocPrint(arena, "{s}: {s}", .{ part.path, problem.text() });
    if (part.ntfs_min == null or part.start == null) return try std.fmt.allocPrint(arena, "how far {s} can be shrunk could not be found out", .{part.path});
    return null;
}

/// The most whole GiB `part` can give up.
pub fn maxGiB(part: Partition) u64 {
    const keep = (part.ntfs_min orelse return 0) +| windows_headroom;
    return (part.size -| keep) / GiB;
}

/// `disk` with `gib` GiB taken off the end of the partition `name`.
pub fn shrink(arena: Allocator, p: Probe, disk: Disk, name: []const u8, gib: u64) Allocator.Error!Result {
    const part = disk.findPartition(name) orelse return .{ .refused = try std.fmt.allocPrint(arena, "{s} is not a partition on {s}", .{ name, disk.path }) };
    if (p.firmware != .uefi or !std.mem.eql(u8, disk.table orelse "", "gpt"))
        return .{ .refused = "shrinking Windows is for UEFI machines with a GPT disk: the new system goes into the unused space" };
    if (try why(arena, p, part)) |text| return .{ .refused = text };
    const max = maxGiB(part);
    if (gib == 0 or gib > max) return .{ .refused = try std.fmt.allocPrint(arena, "{s} can give up at most {d} GiB, and {d} was asked for", .{ part.path, max, gib }) };

    const sector = disk.sector_size;
    const unit = MiB / sector;
    const start = part.start.?;
    const old_end = start + part.size / sector;
    // Both ends of the freed stretch on a MiB.
    const new_end = std.mem.alignBackward(u64, old_end - gib * GiB / sector, unit);
    const free_end = std.mem.alignBackward(u64, old_end, unit);
    const sectors = new_end - start;

    const parts = try arena.dupe(Partition, disk.partitions);
    for (parts) |*q| if (std.mem.eql(u8, q.path, part.path)) {
        q.size = sectors * sector;
        q.ntfs_bytes = sectors * sector;
    };
    var after = disk;
    after.partitions = parts;
    after.free = .{ .start = new_end, .sectors = free_end - new_end, .sector_size = sector };
    return .{ .ok = .{ .part = part, .bytes = sectors * sector, .sectors = sectors, .disk = after } };
}

test "the freed stretch starts where the shrunk partition ends, and Windows keeps its headroom" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var parts = [_]Partition{.{ .name = "sda3", .path = "/dev/sda3", .number = 3, .size = 200 * GiB, .start = 2048, .ntfs_bytes = 200 * GiB, .ntfs_min = 50 * GiB }};
    const disk: Disk = .{ .name = "sda", .path = "/dev/sda", .kind = "disk", .size = 256 * GiB, .table = "gpt", .partitions = &parts };
    var p: Probe = .{ .firmware = .uefi, .efivars_rw = true, .is_live = true, .live_medium_source = null, .rootfs_size = null, .kernel = null, .disks = &.{disk}, .tools = &candidate_tools };
    try std.testing.expectEqual(@as(u64, 146), maxGiB(parts[0]));
    try std.testing.expect((try shrink(arena, p, disk, "sda3", 147)) == .refused);
    const s = (try shrink(arena, p, disk, "sda3", 60)).ok;
    try std.testing.expectEqual(140 * GiB, s.bytes);
    try std.testing.expectEqual(2048 + 140 * GiB / 512, s.disk.free.?.start);
    try std.testing.expectEqual(60 * GiB, s.disk.free.?.bytes());
    parts[0].ntfs_problem = .hibernated;
    try std.testing.expect(std.mem.indexOf(u8, (try shrink(arena, p, disk, "sda3", 60)).refused, "hibernated") != null);
    parts[0].ntfs_problem = null;
    p.tools = &.{};
    try std.testing.expect(std.mem.indexOf(u8, (try shrink(arena, p, disk, "sda3", 60)).refused, "ntfsresize") != null);
}
