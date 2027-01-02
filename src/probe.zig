//! Reads the machine and returns plain data: firmware, disks and partitions,
//! the live medium, `rootfs.size`. Implements SPEC.md 5.1, 5.2 and 6.1.
//!
//! Everything is allocated from the caller's arena. A probe can come from
//! the running machine (`live`) or from a recorded fixture (`fromFixture`).

const std = @import("std");
const fs_mod = @import("fs.zig");
const bl_mod = @import("bootloader.zig");
const windows = @import("windows.zig");
const answers_mod = @import("answers.zig");
const secure_boot_var = "/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c";
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;

/// Boot firmware type.
pub const Firmware = enum { uefi, bios };

/// One partition, as `lsblk` reports it.
pub const Partition = struct {
    /// Kernel name, e.g. "nvme0n1p2".
    name: []const u8,
    /// Device node, e.g. "/dev/nvme0n1p2".
    path: []const u8,
    /// 1-based partition number.
    number: u32,
    size: u64,
    fstype: ?[]const u8 = null,
    label: ?[]const u8 = null,
    uuid: ?[]const u8 = null,
    partuuid: ?[]const u8 = null,
    /// GPT type GUID (lowercase) or MBR type byte as "0xef".
    parttype: ?[]const u8 = null,
    mounted: bool = false,
    /// Whether `\EFI\BOOT\BOOTX64.EFI` exists on this partition. Null when
    /// unknown (not an ESP, or not looked at); the plan then assumes it does.
    has_bootx64: ?bool = null,
    /// Whether Windows Boot Manager is on this FAT partition. Null when not looked at.
    has_windows_loader: ?bool = null,
    /// The size an NTFS filesystem here says it has, from its boot sector. Null when there is none.
    ntfs_bytes: ?u64 = null,
    /// What `ntfsresize --info` says that filesystem could be shrunk to, in bytes.
    ntfs_min: ?u64 = null,
    /// Why that NTFS is not safe to change.
    ntfs_problem: ?NtfsProblem = null,
    /// First sector, on a GPT disk.
    start: ?u64 = null,

    /// NTFS larger than its partition: the partition was shrunk without the filesystem (cfdisk's Resize does
    /// that), and files past the new end are lost as soon as something else is written there.
    pub fn ntfsCutShort(self: Partition) bool {
        return (self.ntfs_bytes orelse 0) > self.size;
    }
};

/// What the read-only NTFS checks can find wrong.
pub const NtfsProblem = enum {
    hibernated,
    unclean,
    needs_check,
    unreadable,

    pub fn text(self: NtfsProblem) []const u8 {
        return switch (self) {
            .hibernated => "Windows is hibernated. Start it, turn off Fast Startup and use Shut down",
            .unclean => "Windows was not shut down cleanly, or Fast Startup is on. Turn Fast Startup off and use Shut down",
            .needs_check => "the filesystem is marked for checking. Start Windows and let it check the drive (chkdsk /f)",
            .unreadable => "the NTFS filesystem could not be checked. Run chkdsk /f in Windows",
        };
    }
};

/// An unused stretch of a GPT disk, 1 MiB aligned at both ends.
pub const Free = struct {
    start: u64,
    sectors: u64,
    sector_size: u64,

    pub fn bytes(self: Free) u64 {
        return self.sectors * self.sector_size;
    }
};

/// One whole block device.
pub const Disk = struct {
    name: []const u8,
    path: []const u8,
    /// lsblk TYPE: "disk", "loop", "rom", ...
    kind: []const u8,
    size: u64,
    model: ?[]const u8 = null,
    /// "nvme", "sata", "usb", ...
    transport: ?[]const u8 = null,
    read_only: bool = false,
    /// "gpt", "dos" or null for no partition table.
    table: ?[]const u8 = null,
    /// Filesystem on the bare disk, if any.
    fstype: ?[]const u8 = null,
    label: ?[]const u8 = null,
    /// Of that filesystem.
    uuid: ?[]const u8 = null,
    mounted: bool = false,
    partitions: []const Partition = &.{},
    /// The largest unused stretch of a GPT disk. Null: none, not GPT, or not looked at.
    free: ?Free = null,
    /// Bytes per sector, from the partition table of a GPT disk.
    sector_size: u64 = 512,

    /// A drive with no partitions (blank, or one filesystem on the bare drive), as something that can be
    /// given a mount point; number 0. Null when it has partitions or is no real drive.
    pub fn whole(self: Disk) ?Partition {
        if (self.partitions.len > 0 or self.size == 0 or !std.mem.eql(u8, self.kind, "disk")) return null;
        if (std.mem.startsWith(u8, self.name, "zram") or std.mem.startsWith(u8, self.name, "ram")) return null;
        return .{ .name = self.name, .path = self.path, .number = 0, .size = self.size, .fstype = self.fstype, .label = self.label, .uuid = self.uuid, .mounted = self.mounted };
    }

    /// A partition, or the whole of a drive that has none.
    pub fn findVolume(self: Disk, name_or_path: []const u8) ?Partition {
        if (self.findPartition(name_or_path)) |p| return p;
        const w = self.whole() orelse return null;
        return if (std.mem.eql(u8, w.name, name_or_path) or std.mem.eql(u8, w.path, name_or_path)) w else null;
    }

    /// Looks a partition up by kernel name or device path.
    pub fn findPartition(self: Disk, name_or_path: []const u8) ?Partition {
        for (self.partitions) |p| {
            if (std.mem.eql(u8, p.name, name_or_path) or std.mem.eql(u8, p.path, name_or_path)) return p;
        }
        return null;
    }
};

/// Everything the planner needs to know about the machine.
pub const Probe = struct {
    firmware: Firmware,
    /// `/sys/firmware/efi/efivars` is mounted read-write.
    efivars_rw: bool,
    /// Secure Boot is on. Null: a BIOS boot, or it couldn't be read.
    secure_boot: ?bool = null,
    /// `/run/live/medium/live/rootfs.sfs` exists.
    is_live: bool,
    /// Device mounted at `/run/live/medium`, e.g. "/dev/sr0" or "/dev/sdb1".
    live_medium_source: ?[]const u8,
    /// Contents of `live/rootfs.size`; null if the file is absent (OPEN 5.2.1).
    rootfs_size: ?u64,
    /// File name of the `vmlinuz-*` kernel inside the system image. Read
    /// from the image so that the plan can stay pure (SPEC.md 5.6.8).
    kernel: ?[]const u8,
    /// The image's kernel packages, from their kernel-keep manifests. An image can carry two: the newest kernel,
    /// and one on the newest series OpenZFS supports (FenrirOS's linux and linux-zfs).
    kernels: []const Kernel = &.{},
    disks: []const Disk,
    /// A package repository medium found (or chosen with `--repo`), if any.
    repo: ?Repo = null,
    /// The live system's own login (removed from the new system): "rescue" on
    /// the rescue image, "live" on the dkde image; read from its /etc/passwd.
    live_user: []const u8 = "rescue",
    /// User and group names the system already has: `useradd` can't make another by that name.
    accounts: []const []const u8 = &.{},
    /// The dinit services of the system image (the live system is the image).
    services: []const Service = &.{},
    /// `services.d` drop-ins that could not be used, one line each.
    bad_service_defaults: []const []const u8 = &.{},
    /// The image has /etc/selinux/config.
    selinux: bool = false,
    /// The image can boot an encrypted root: cryptsetup, dkinitramfs and the unlock hook.
    luks: bool = false,
    /// The image can boot a ZFS root: zpool, the module for its kernel, dkinitramfs and the import hook.
    zfs: bool = false,
    /// The image has dkinitramfs, so a root whose filesystem is a module can be booted.
    initramfs: bool = false,
    /// The image honours `fenriros.text` on the kernel command line (the `text-boot` service).
    text_boot: bool = false,
    /// Network interfaces of the live system (not `lo`).
    net_ifaces: []const NetIface = &.{},
    /// Which network stack the image has (the target is a copy of it).
    net_stack: NetStack = .none,
    /// Connection files of the live NetworkManager (the session's own setup).
    live_connections: []const []const u8 = &.{},
    /// Which of `fs.candidate_tools` (mkfs.btrfs, mkfs.xfs, zpool, ...) are in PATH on the live disc.
    tools: []const []const u8 = &.{},
    /// Which of `fs.kernel_symbols` (BTRFS_FS, XFS_FS) are `=y` in the target kernel's config.
    kernel_builtin: []const []const u8 = &.{},
    /// Which of `bootloader.candidate_paths` (GRUB's platform modules, systemd-boot's EFI files) exist.
    paths: []const []const u8 = &.{},

    /// Looks a disk up by kernel name or device path.
    pub fn findDisk(self: Probe, name_or_path: []const u8) ?Disk {
        for (self.disks) |d| {
            if (std.mem.eql(u8, d.name, name_or_path) or std.mem.eql(u8, d.path, name_or_path)) return d;
        }
        return null;
    }

    /// Whether `disk` holds the live medium (the device itself, or one of
    /// its partitions, is what's mounted at /run/live/medium).
    pub fn holdsLiveMedium(self: Probe, disk: Disk) bool {
        const src = self.live_medium_source orelse return false;
        if (std.mem.eql(u8, disk.path, src)) return true;
        for (disk.partitions) |p| {
            if (std.mem.eql(u8, p.path, src)) return true;
        }
        return false;
    }
};

/// Why a disk can't be a target (SPEC.md 5.2).
pub const Ineligible = enum {
    live_medium,
    mounted,
    not_a_disk,
    read_only,
    too_small,

    /// Human-readable reason, shown under the disk list.
    pub fn text(self: Ineligible) []const u8 {
        return switch (self) {
            .live_medium => "holds the live medium",
            .mounted => "has a mounted partition, or one in use",
            .not_a_disk => "not a physical disk (loop, RAM, zram or optical)",
            .read_only => "read-only",
            .too_small => "smaller than the minimum size",
        };
    }
};

const MiB: u64 = 1024 * 1024;
const GiB: u64 = 1024 * MiB;

/// Minimum whole-disk size for a system image of `rootfs_size` bytes:
/// image + 25% free + 512 MiB ESP, rounded up to a whole GiB (SPEC.md 5.2.1).
pub fn minDiskSize(rootfs_size: u64) u64 {
    const need = rootfs_size + rootfs_size / 4 + 512 * MiB;
    return (need + GiB - 1) / GiB * GiB;
}

/// The ESP of an automatic layout, in MiB (SPEC.md 5.3.1): 1 GiB when the disk has room, else 512 MiB. A bigger
/// ESP holds more kernels and initramfs images (systemd-boot keeps them there) and firmware updates. "Room": at
/// least 32 GiB, where the extra 512 MiB is under 2% of the disk, and at least the minimum size (with the 2 GiB
/// /boot of the layouts that have one) plus those 512 MiB, so the bigger ESP never leaves the root less than the
/// size check promised.
pub fn autoEspMiB(disk_size: u64, rootfs_size: ?u64, separate_boot: bool) u64 {
    const min = if (rootfs_size) |rs| minDiskSize(rs) else 0;
    const need = min + (if (separate_boot) 2 * GiB else 0) + 512 * MiB;
    return if (disk_size >= 32 * GiB and disk_size >= need) 1024 else 512;
}

/// Minimum root partition size when partitions already exist (5.3.3):
/// the minimum disk size less the ESP's share.
pub fn minRootSize(rootfs_size: u64) u64 {
    return minDiskSize(rootfs_size) - 512 * MiB;
}

/// Returns why `disk` can't be installed to, or null if it can.
/// `check_size` is false for the existing-partitions path, where the size
/// of the chosen root partition is checked instead.
pub fn ineligible(p: Probe, disk: Disk, check_size: bool) ?Ineligible {
    if (!std.mem.eql(u8, disk.kind, "disk")) return .not_a_disk;
    if (std.mem.startsWith(u8, disk.name, "zram") or std.mem.startsWith(u8, disk.name, "ram")) return .not_a_disk;
    if (p.holdsLiveMedium(disk)) return .live_medium;
    if (disk.mounted) return .mounted;
    for (disk.partitions) |part| if (part.mounted) return .mounted;
    if (disk.read_only) return .read_only;
    if (check_size) if (p.rootfs_size) |rs| if (disk.size < minDiskSize(rs)) return .too_small;
    return null;
}

// ---------------------------------------------------------------- network

pub const NetIface = struct {
    name: []const u8,
    wireless: bool = false,
};

/// NetworkManager (dkde), dhcpcd + wpa_supplicant (rescue's base-net), or neither.
pub const NetStack = enum { networkmanager, dhcpcd, none };

/// The services that make up the network stack.
pub const net_service_names = [_][]const u8{ "networkmanager", "wpa_supplicant", "dhcpcd" };

pub const nm_connections_dir = "/etc/NetworkManager/system-connections";

fn detectStack(arena: Allocator, io: Io, root: []const u8, services: []const Service) NetStack {
    if (findService(services, "networkmanager") != null or existsIn(arena, io, root, "/usr/sbin/NetworkManager") or existsIn(arena, io, root, "/usr/bin/NetworkManager")) return .networkmanager;
    if (findService(services, "dhcpcd") != null or existsIn(arena, io, root, "/usr/sbin/dhcpcd") or existsIn(arena, io, root, "/sbin/dhcpcd")) return .dhcpcd;
    return .none;
}

fn readNetIfaces(arena: Allocator, io: Io) Allocator.Error![]const NetIface {
    var out: std.ArrayList(NetIface) = .empty;
    var d = Io.Dir.cwd().openDir(io, "/sys/class/net", .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (std.mem.eql(u8, e.name, "lo")) continue;
        const wl = try std.fmt.allocPrint(arena, "/sys/class/net/{s}/wireless", .{e.name});
        try out.append(arena, .{ .name = try arena.dupe(u8, e.name), .wireless = exists(io, wl) });
    }
    std.mem.sort(NetIface, out.items, {}, struct {
        fn lt(_: void, a: NetIface, b: NetIface) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return out.items;
}

fn readConnections(arena: Allocator, io: Io) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, nm_connections_dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .file and e.name[0] != '.') try out.append(arena, try arena.dupe(u8, e.name));
    }
    return out.items;
}

// ---------------------------------------------------------------- services

/// One dinit service of the image.
pub const Service = struct {
    name: []const u8,
    /// First comment line or `description =` of the service file; may be empty.
    label: []const u8 = "",
    /// Linked from /etc/dinit.d/boot.d: started at boot.
    enabled: bool = false,
    /// The file is in /usr/lib/dinit.d rather than /etc/dinit.d.
    in_usr: bool = false,
    /// Listens on the network (a server): shown marked, never changed by default.
    network: bool = false,
    /// Needed to boot or log in: not offered for switching off.
    core: bool = false,
    /// A service this one depends on (depends-on, depends-ms, waits-for) is not
    /// in the image: enabling it would stop dinit at boot ("could not load
    /// dependency"). Null when all are there.
    missing_dep: ?[]const u8 = null,
    /// Worth keeping, not needed: it may be switched off, after a confirmation.
    recommended: bool = false,
    /// What the image's `services.d` drop-ins ask for; null when they don't name it.
    preset: ?bool = null,

    /// On or off before the user or the answers file says otherwise.
    pub fn wanted(self: Service) bool {
        return self.preset orelse self.enabled;
    }

    /// Where `boot.d/<name>` points when enabled (dkbuild's image step).
    pub fn linkTarget(self: Service, arena: Allocator) ![]const u8 {
        return if (self.in_usr) std.fmt.allocPrint(arena, "/usr/lib/dinit.d/{s}", .{self.name}) else std.fmt.allocPrint(arena, "../{s}", .{self.name});
    }
};

const network_services = [_][]const u8{
    "sshd",       "firewalld",  "cupsd",          "cups",           "httpd",   "nginx",  "smbd",     "nmbd",    "samba",      "nfsd",      "rpcbind", "avahi-daemon",
    "avahi",      "named",      "bind",           "dhcpd",          "dnsmasq", "vsftpd", "exim",     "postfix", "dovecot",    "mariadb",   "mysqld",  "postgresql",
    "redis",      "ntpd",       "chronyd",        "incusd",         "incus",   "sddm",   "libvirtd", "docker",  "containerd", "mosquitto", "snmpd",   "telnetd",
    "bluetoothd", "tailscaled", "wpa_supplicant", "networkmanager",
};

/// Live-medium services that never belong on an installed system: not listed, so they can't be enabled
/// (the plan still removes them from the copy).
/// Not listed: they are not switches. Another service may depend on one, which is then not "missing".
const hidden_services = [_][]const u8{ "dkinstall-auto", "elogind-prepare", "selinux-dev", "text-boot" };
/// Services the system needs to boot and log in: not offered for switching off.
const core_services = [_][]const u8{ "boot", "udevd", "udev-trigger", "udev-settle", "modules", "loginready", "rcboot", "single", "recovery", "system", "early-filesystems", "early-devices", "mount-all", "remount-rootfs", "hostname", "cgroups", "tmpfiles", "filesystems", "late-filesystems", "rootrw" };

/// Good to have, so they start ticked, but nothing breaks without them: switching one off asks first.
const recommended_services = [_][]const u8{ "rootfscheck", "auxfscheck", "fsck", "syslogd", "hwclock", "dbus", "seatd", "dbus-prepare", "sshd-keys" };

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The label of a dinit service file: its first plain comment line (not a
/// `#!` line) or a `description =` line.
pub fn serviceLabel(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| : (n += 1) {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, l, "description")) {
            if (std.mem.indexOfScalar(u8, l, '=')) |eq| return std.mem.trim(u8, l[eq + 1 ..], " \t");
        }
        if (l.len > 1 and l[0] == '#' and l[1] != '!') {
            const t = std.mem.trim(u8, l[1..], " #\t");
            if (t.len > 0) return t;
        }
        if (n > 12) break;
    }
    return "";
}

/// The first ordinary login (uid 1000-59999 with a /home directory) in /etc/passwd; empty if
/// there is none (nothing to remove then).
pub fn liveUser(arena: Allocator, io: Io, root: []const u8) []const u8 {
    const text = readIn(arena, io, root, "/etc/passwd") orelse return "";
    return firstOrdinaryUser(text) orelse "";
}

/// Appends the names (first field) of a passwd or group file.
pub fn accountNames(arena: Allocator, out: *std.ArrayList([]const u8), text: []const u8) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        if (colon > 0 and l[0] != '#') try out.append(arena, l[0..colon]);
    }
}

fn readAccounts(arena: Allocator, io: Io, root: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "/etc/passwd", "/etc/group" }) |path| {
        if (readIn(arena, io, root, path)) |text| try accountNames(arena, &out, text);
    }
    return out.items;
}

pub fn firstOrdinaryUser(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ':');
        const name = f.next() orelse continue;
        _ = f.next();
        const uid = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        _ = f.next();
        _ = f.next();
        const home = f.next() orelse continue;
        if (uid >= 1000 and uid < 60000 and std.mem.startsWith(u8, home, "/home/")) return name;
    }
    return null;
}

/// The first `depends-on`/`depends-ms`/`waits-for` name in `text` that is not
/// among `services`; null if all are there.
pub fn missingDependency(text: []const u8, services: []const Service) ?[]const u8 {
    var deps: Dependencies = .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    while (deps.next()) |name| if (findService(services, name) == null and !inList(&hidden_services, name)) return name;
    return null;
}

/// Reads /etc/dinit.d and /usr/lib/dinit.d (files only) and boot.d of the system at `root`.
pub fn readServices(arena: Allocator, io: Io, root: []const u8) Allocator.Error![]Service {
    var out: std.ArrayList(Service) = .empty;
    const dirs = [_]struct { path: []const u8, usr: bool }{ .{ .path = "/etc/dinit.d", .usr = false }, .{ .path = "/usr/lib/dinit.d", .usr = true } };
    for (dirs) |dd| {
        const dir_path = try std.fmt.allocPrint(arena, "{s}{s}", .{ root, dd.path });
        var d = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            if (e.name.len == 0 or e.name[0] == '.') continue;
            if (std.mem.endsWith(u8, e.name, ".sh") or std.mem.endsWith(u8, e.name, ".md")) continue;
            var dup = false;
            for (out.items) |o| if (std.mem.eql(u8, o.name, e.name)) {
                dup = true;
            };
            if (dup or inList(&hidden_services, e.name)) continue;
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dd.path, e.name });
            const label = if (readIn(arena, io, root, path)) |t| try arena.dupe(u8, serviceLabel(t)) else "";
            const link = try std.fmt.allocPrint(arena, "{s}/etc/dinit.d/boot.d/{s}", .{ root, e.name });
            try out.append(arena, .{
                .name = try arena.dupe(u8, e.name),
                .label = label,
                // The link itself: an absolute target would be looked up outside `root`.
                .enabled = linkPresent(io, link),
                .in_usr = dd.usr,
                .network = inList(&network_services, e.name),
                .core = inList(&core_services, e.name) or serialTty(e.name),
                .recommended = inList(&recommended_services, e.name),
            });
        }
    }
    std.mem.sort(Service, out.items, {}, struct {
        fn lt(_: void, a: Service, b: Service) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    const texts = try arena.alloc([]const u8, out.items.len);
    for (out.items, texts) |sv, *text| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ if (sv.in_usr) "/usr/lib/dinit.d" else "/etc/dinit.d", sv.name });
        text.* = readIn(arena, io, root, path) orelse "";
    }
    markMissingDependencies(out.items, texts);
    for (out.items, texts) |sv, t| if (std.mem.eql(u8, sv.name, "boot")) markLegacyTty1(out.items, t);
    return out.items;
}

/// Drop-in directories, in the order they are read: packages first, then the image's own. A later file wins.
const service_default_dirs = [_][]const u8{ "/usr/lib/dkinstaller/services.d", "/etc/dkinstaller/services.d" };

/// Sets `preset` from the `*.toml` drop-ins of the system at `root`. Names the image has no service for are ignored,
/// as is switching off a needed service or switching on one with a missing dependency. Returns one line for each
/// file that could not be used.
pub fn applyServiceDefaults(arena: Allocator, io: Io, root: []const u8, services: []Service) Allocator.Error![]const []const u8 {
    var bad: std.ArrayList([]const u8) = .empty;
    var asked: std.StringArrayHashMapUnmanaged(bool) = .empty;
    for (service_default_dirs) |dir| {
        var d = Io.Dir.cwd().openDir(io, try std.fmt.allocPrint(arena, "{s}{s}", .{ root, dir }), .{ .iterate = true }) catch continue;
        defer d.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (std.mem.endsWith(u8, e.name, ".toml")) try names.append(arena, try arena.dupe(u8, e.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (names.items) |name| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
            const text = readIn(arena, io, root, path) orelse {
                try bad.append(arena, try std.fmt.allocPrint(arena, "{s}: can't be read", .{path}));
                continue;
            };
            var diag: answers_mod.Diag = .{};
            const file = answers_mod.parseServiceDefaults(arena, text, &diag) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try bad.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, diag.message }));
                    continue;
                },
            };
            for (file.enable) |n| try asked.put(arena, n, true);
            for (file.disable) |n| try asked.put(arena, n, false);
        }
    }
    for (services) |*sv| {
        const on = asked.get(sv.name) orelse continue;
        if (!on and sv.core) continue;
        // Whether this one runs is the SELinux mode, which a package default does not decide.
        if (std.mem.eql(u8, sv.name, "selinux")) continue;
        if (on and !sv.enabled and sv.missing_dep != null) continue;
        sv.preset = on;
    }
    // A console keeps its agetty when the dkconsole meant to replace it can't be switched on.
    for (services) |*sv| {
        if (ttyOf(sv.name) == null or sv.preset != false) continue;
        var buf: [32]u8 = undefined;
        const alt = std.fmt.bufPrint(&buf, "dk{s}", .{sv.name}) catch continue;
        const other = findService(services, alt) orelse continue;
        if ((asked.get(alt) orelse false) and !other.wanted()) sv.preset = null;
    }
    return bad.items;
}

/// The serial console (`ttyS0`): not switched off here. Every other text console is a choice: `tty1` to `tty12` (agetty) and
/// `dktty1` to `dktty12` (dkconsole). The image says which are on by default (links in boot.d): tty1 agetty, tty2 to tty6 dkconsole
/// or agetty, tty7 the graphical login, the rest off.
fn serialTty(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "ttyS");
}

/// Older dinit-services (up to 1-r27) start `tty1` from the `boot` service itself (`depends-ms: tty1`), not from boot.d: it is on whatever
/// boot.d says, and switching it off would do nothing. Newer ones link it in boot.d like the others.
pub fn markLegacyTty1(services: []Service, boot_text: []const u8) void {
    if (std.mem.indexOf(u8, boot_text, "depends-ms: tty1") == null) return;
    for (services) |*sv| if (std.mem.eql(u8, sv.name, "tty1")) {
        sv.enabled = true;
        sv.core = true;
    };
}

/// The console number of an agetty `ttyN` or dkconsole `dkttyN` service; null for any other name.
fn ttyOf(name: []const u8) ?struct { n: []const u8, dk: bool } {
    const dk = std.mem.startsWith(u8, name, "dktty");
    const rest = name[if (dk) 5 else if (std.mem.startsWith(u8, name, "tty")) @as(usize, 3) else return null..];
    if (rest.len == 0) return null;
    for (rest) |c| if (c < '0' or c > '9') return null;
    return .{ .n = rest, .dk = dk };
}

test "a hidden service is not a missing dependency" {
    const none = [_]Service{};
    try std.testing.expectEqual(null, missingDependency("depends-on: elogind-prepare\nwaits-for: selinux-dev\n", &none));
    try std.testing.expectEqualStrings("dbus", missingDependency("depends-on: elogind-prepare\ndepends-on: dbus\n", &none).?);
}

/// Sets `missing_dep` from each service's file (`texts`, in the same order), through any
/// number of services in between.
pub fn markMissingDependencies(services: []Service, texts: []const []const u8) void {
    for (services, texts) |*sv, t| sv.missing_dep = missingDependency(t, services);
    var changed = true;
    while (changed) {
        changed = false;
        for (services, texts) |*sv, t| {
            if (sv.missing_dep != null) continue;
            var deps: Dependencies = .{ .lines = std.mem.splitScalar(u8, t, '\n') };
            while (deps.next()) |name| {
                const dep = findService(services, name) orelse continue;
                if (dep.missing_dep) |missing| {
                    sv.missing_dep = missing;
                    changed = true;
                    break;
                }
            }
        }
    }
}

/// The names after `depends-on`, `depends-ms` and `waits-for` in a service file.
const Dependencies = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn next(self: *Dependencies) ?[]const u8 {
        while (self.lines.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \t\r");
            for ([_][]const u8{ "depends-on", "depends-ms", "waits-for" }) |key| {
                if (!std.mem.startsWith(u8, l, key)) continue;
                var rest = std.mem.trim(u8, l[key.len..], " \t");
                if (rest.len == 0 or (rest[0] != ':' and rest[0] != '=')) continue;
                rest = std.mem.trim(u8, rest[1..], " \t");
                if (rest.len > 0) return rest;
            }
        }
        return null;
    }
};

pub fn findService(services: []const Service, name: []const u8) ?Service {
    for (services) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// NTP daemons in the order the installer prefers them.
pub const ntp_services = [_][]const u8{ "chronyd", "ntpd", "openntpd", "ntpsec" };

/// The NTP service the image has, if any.
pub fn ntpService(services: []const Service) ?Service {
    for (ntp_services) |n| if (findService(services, n)) |s| return s;
    return null;
}

/// What is lost when a recommended service is off; null for any other service.
pub fn recommendedWhy(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "rootfscheck") or std.mem.eql(u8, name, "auxfscheck") or std.mem.eql(u8, name, "fsck"))
        return "Filesystems are not checked at boot, so a damaged one is mounted as it is.";
    if (std.mem.eql(u8, name, "syslogd")) return "Nothing writes the system log.";
    if (std.mem.eql(u8, name, "dbus") or std.mem.eql(u8, name, "dbus-prepare"))
        return "Programs that talk over the system message bus (desktops, NetworkManager, Bluetooth) may not work. dinit still starts it when something you ticked depends on it.";
    if (std.mem.eql(u8, name, "seatd")) return "A desktop session may not get access to the screen and input devices, unless elogind is on instead.";
    if (std.mem.eql(u8, name, "sshd-keys")) return "sshd's host keys are not generated, so ssh logins fail until they exist. dinit still starts it when sshd depends on it.";
    if (std.mem.eql(u8, name, "hwclock")) return "The clock is not set from the hardware clock at boot, or saved to it at shutdown.";
    return null;
}

/// Two ticked services that work against each other. A warning only: they can run together.
pub const Conflict = struct { a: []const u8, b: []const u8, why: []const u8 };

/// The conflicts among the services that are on (`on[i]` is for `services[i]`).
pub fn serviceConflicts(arena: Allocator, services: []const Service, on: []const bool) Allocator.Error![]const Conflict {
    var out: std.ArrayList(Conflict) = .empty;
    var first_ntp: ?[]const u8 = null;
    for (services, on) |sv, is_on| {
        if (!is_on or !inList(&ntp_services, sv.name)) continue;
        if (first_ntp) |f| {
            try out.append(arena, .{ .a = f, .b = sv.name, .why = "Two NTP daemons both adjust the clock and fight each other. Keep one." });
        } else first_ntp = sv.name;
    }
    if (first_ntp) |n| for (services, on) |sv, is_on| {
        if (is_on and std.mem.eql(u8, sv.name, "hwclock"))
            try out.append(arena, .{ .a = n, .b = sv.name, .why = "Both set the clock: hwclock loads the hardware clock at boot and the NTP daemon then corrects it. Harmless if the hardware clock is right." });
    };
    // Somebody has to be able to log in at the machine: a text console, or a graphical login.
    {
        var first_tty: ?[]const u8 = null;
        var any_on = false;
        for (services, on) |sv, is_on| {
            if (ttyOf(sv.name) != null) {
                if (first_tty == null) first_tty = sv.name;
                if (is_on) any_on = true;
            }
            if (is_on and (std.mem.eql(u8, sv.name, "greetd") or std.mem.eql(u8, sv.name, "sddm"))) any_on = true;
        }
        if (first_tty) |f| if (!any_on)
            try out.append(arena, .{ .a = f, .b = "every console", .why = "No text console (tty1 to tty12, dktty1 to dktty12) and no graphical login is switched on, so nobody could log in at this machine. Keep at least one." });
    }
    // The seat: seatd or elogind give the session its screen and input devices; only one may run (the plan refuses both),
    // and greetd starts after them but starts neither.
    {
        var seatd = false;
        var elogind = false;
        var login: ?[]const u8 = null;
        for (services, on) |sv, is_on| {
            if (!is_on) continue;
            if (std.mem.eql(u8, sv.name, "seatd")) seatd = true;
            if (std.mem.eql(u8, sv.name, "elogind")) elogind = true;
            if (std.mem.eql(u8, sv.name, "greetd") or std.mem.eql(u8, sv.name, "sddm")) login = sv.name;
        }
        if (seatd and elogind)
            try out.append(arena, .{ .a = "seatd", .b = "elogind", .why = "Both give the desktop its screen and input devices and fight over them. Keep one: elogind also lets the desktop shut down without a password." });
        if (login) |l| if (!seatd and !elogind)
            try out.append(arena, .{ .a = l, .b = "seatd or elogind", .why = "The graphical login needs seatd or elogind for the screen and input devices, and does not start either itself. Switch one on." });
    }
    // The graphical login (greetd, sddm) runs on tty7: a text login there would fight it for the screen.
    for (services, on) |sv, is_on| {
        if (!is_on or !(std.mem.eql(u8, sv.name, "greetd") or std.mem.eql(u8, sv.name, "sddm"))) continue;
        for (services, on) |other, other_on| {
            if (other_on and (std.mem.eql(u8, other.name, "tty7") or std.mem.eql(u8, other.name, "dktty7")))
                try out.append(arena, .{ .a = sv.name, .b = other.name, .why = "The graphical login runs on tty7, so a text login on tty7 would take the screen from it. Use tty8 to tty12 instead." });
        }
    }
    // One console can only run one login program: agetty (ttyN) or dkconsole (dkttyN), not both.
    for (services, on) |sv, is_on| {
        const t = ttyOf(sv.name) orelse continue;
        if (!is_on or t.dk) continue;
        for (services, on) |other, other_on| {
            const o = ttyOf(other.name) orelse continue;
            if (other_on and o.dk and std.mem.eql(u8, o.n, t.n))
                try out.append(arena, .{ .a = sv.name, .b = other.name, .why = "agetty and dkconsole both want the same console, so only one of them gets it. Keep one." });
        }
    }
    return out.items;
}

test "every text console is a choice: both agetty and dkconsole on one console conflict, tty7 clashes with the graphical login, no console at all is a warning" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    try std.testing.expect(serialTty("ttyS0") and !serialTty("tty1") and !serialTty("tty12") and !serialTty("dktty7"));
    // dkconsole on tty2 and agetty on tty1: fine. Both on tty1: a conflict.
    const svcs = [_]Service{ .{ .name = "dktty1" }, .{ .name = "dktty2" }, .{ .name = "tty1" }, .{ .name = "tty2" }, .{ .name = "tty3" } };
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &svcs, &.{ false, true, true, false, true })).len);
    const c = try serviceConflicts(arena, &svcs, &.{ true, false, true, true, true });
    try std.testing.expectEqual(@as(usize, 1), c.len);
    try std.testing.expectEqualStrings("tty1", c[0].a);
    try std.testing.expectEqualStrings("dktty1", c[0].b);
    // the graphical login is on tty7
    const gui = [_]Service{ .{ .name = "greetd" }, .{ .name = "tty7" }, .{ .name = "tty8" }, .{ .name = "elogind" } };
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &gui, &.{ true, false, true, true })).len);
    const g = try serviceConflicts(arena, &gui, &.{ true, true, true, true });
    try std.testing.expectEqual(@as(usize, 1), g.len);
    try std.testing.expectEqualStrings("tty7", g[0].b);
    // no text console on: a warning, unless a graphical login is
    const none = try serviceConflicts(arena, &svcs, &.{ false, false, false, false, false });
    try std.testing.expectEqual(@as(usize, 1), none.len);
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &gui, &.{ true, false, false, true })).len);
}

test "an older dinit-services starts tty1 from boot: it stays on and cannot be switched off" {
    var svcs = [_]Service{ .{ .name = "tty1" }, .{ .name = "tty2" } };
    markLegacyTty1(&svcs, "type = internal\ndepends-ms: tty1\nwaits-for.d: boot.d\n");
    try std.testing.expect(svcs[0].enabled and svcs[0].core and !svcs[1].enabled and !svcs[1].core);
    var newer = [_]Service{.{ .name = "tty1" }};
    markLegacyTty1(&newer, "type = internal\nwaits-for.d: boot.d\n");
    try std.testing.expect(!newer[0].enabled and !newer[0].core);
}

test "conflicts: seatd with elogind, and a graphical login with neither" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const svcs = [_]Service{ .{ .name = "elogind" }, .{ .name = "greetd" }, .{ .name = "seatd" }, .{ .name = "tty1" } };
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &svcs, &.{ true, true, false, true })).len);
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &svcs, &.{ false, true, true, true })).len);
    const both = try serviceConflicts(arena, &svcs, &.{ true, true, true, true });
    try std.testing.expectEqual(@as(usize, 1), both.len);
    try std.testing.expectEqualStrings("elogind", both[0].b);
    const neither = try serviceConflicts(arena, &svcs, &.{ false, true, false, true });
    try std.testing.expectEqual(@as(usize, 1), neither.len);
    try std.testing.expectEqualStrings("greetd", neither[0].a);
    // a text-only system needs neither
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &svcs, &.{ false, false, false, true })).len);
}

test "conflicts: two NTP daemons, and an NTP daemon with hwclock" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const svcs = [_]Service{ .{ .name = "chronyd" }, .{ .name = "hwclock" }, .{ .name = "ntpd" }, .{ .name = "sshd" } };
    try std.testing.expectEqual(@as(usize, 0), (try serviceConflicts(arena, &svcs, &.{ false, true, false, true })).len);
    const one = try serviceConflicts(arena, &svcs, &.{ true, true, false, true });
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("hwclock", one[0].b);
    const all = try serviceConflicts(arena, &svcs, &.{ true, true, true, false });
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expect(!(Service{ .name = "auxfscheck", .recommended = true }).core);
    try std.testing.expect(!inList(&core_services, "auxfscheck") and inList(&recommended_services, "auxfscheck"));
    for ([_][]const u8{ "dbus", "seatd", "dbus-prepare", "sshd-keys" }) |n| {
        try std.testing.expect(!inList(&core_services, n) and inList(&recommended_services, n) and recommendedWhy(n) != null);
    }
    try std.testing.expect(inList(&core_services, "hostname"));
}

// ---------------------------------------------------------------- repository

/// Where the repository disc is looked for when `--repo` is not given.
pub const repo_mounts = [_][]const u8{ "/mnt/cdrom", "/mnt/repo", "/media/cdrom", "/run/live/medium-repo", "/run/live/medium" };
/// Where the installer mounts a repository device itself (read-only).
pub const repo_mount_point = "/mnt/cdrom";
/// Index file names, newest format first.
pub const repo_indexes = [_][]const u8{ "Packages.adb", "APKINDEX.tar.gz" };
/// Package-set list names, in the order tried.
pub const repo_set_files = [_][]const u8{ "packages-sets.txt", "sets.txt" };

/// A named group of packages offered on the packages screen.
pub const PackageSet = struct {
    name: []const u8,
    description: []const u8,
    packages: []const []const u8,
};

/// A package repository on a mounted medium: `<root>/apks/<arch>/` or
/// `<root>/data/apks/<arch>/` (what `dkbuild discs` writes) with an index.
pub const Repo = struct {
    /// Mount point (or directory) of the medium.
    root: []const u8,
    /// The `apks/<arch>` directory, absolute.
    dir: []const u8,
    /// `dir` relative to `root`, e.g. "data/apks/x86_64".
    rel_dir: []const u8,
    /// "Packages.adb" or "APKINDEX.tar.gz".
    index: []const u8,
    /// Directory holding the signing key(s), absolute; null if none was found.
    key_dir: ?[]const u8 = null,
    /// Key files (`*.pub`) in `key_dir`, absolute.
    keys: []const []const u8 = &.{},
    /// Every key in `keys` is one the system image already trusts. Otherwise the medium
    /// vouches for itself, and the user has to agree to that.
    keys_trusted: bool = false,
    /// From `packages-sets.txt` / `sets.txt`; empty when the medium has none.
    sets: []const PackageSet = &.{},
    /// The installer mounted `mounted_dev` itself, so the plan unmounts it.
    mounted_dev: ?[]const u8 = null,

    /// What `apk --repository` takes: the index file for Packages.adb, the
    /// directory for an APKINDEX.tar.gz repository.
    pub fn apkArg(self: Repo, arena: Allocator) ![]const u8 {
        if (std.mem.eql(u8, self.index, "Packages.adb")) return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.dir, self.index });
        return self.dir;
    }
};

pub const RepoError = error{ RepoMissing, RepoNoLayout, OutOfMemory };

/// The architecture directory name apk uses on this build.
pub fn repoArch() []const u8 {
    return switch (@import("builtin").cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => @tagName(@import("builtin").cpu.arch),
    };
}

fn isDir(io: Io, path: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn indexIn(io: Io, dir: []const u8, arena: Allocator) ?[]const u8 {
    for (repo_indexes) |name| {
        const p = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch return null;
        Io.Dir.cwd().access(io, p, .{}) catch continue;
        return name;
    }
    return null;
}

/// `name | description | pkg pkg ...` per line; `#` starts a comment.
/// Lines without three fields or without packages are ignored.
pub fn parseSets(arena: Allocator, text: []const u8) Allocator.Error![]const PackageSet {
    var out: std.ArrayList(PackageSet) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var f = std.mem.splitScalar(u8, line, '|');
        const name = std.mem.trim(u8, f.next() orelse continue, " \t");
        const desc = std.mem.trim(u8, f.next() orelse continue, " \t");
        const pk = std.mem.trim(u8, f.rest(), " \t");
        if (name.len == 0 or pk.len == 0) continue;
        var pkgs: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, pk, " \t");
        while (it.next()) |t| try pkgs.append(arena, try arena.dupe(u8, t));
        try out.append(arena, .{ .name = try arena.dupe(u8, name), .description = try arena.dupe(u8, desc), .packages = pkgs.items });
    }
    return out.items;
}

/// Where the image (or, without the image mount, the running system) keeps the keys apk trusts.
const trusted_key_dirs = [_][]const u8{ image_mount ++ "/etc/apk/keys", image_mount ++ "/usr/share/apk/keys", "/etc/apk/keys", "/usr/share/apk/keys" };

/// Whether every file in `keys` has the same contents as some file in `dirs`.
pub fn allTrusted(arena: Allocator, io: Io, keys: []const []const u8, dirs: []const []const u8) bool {
    next: for (keys) |key| {
        const want = readSmall(arena, io, key) orelse return false;
        for (dirs) |dir| {
            var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, e.name }) catch return false;
                const have = readSmall(arena, io, path) orelse continue;
                if (std.mem.eql(u8, have, want)) continue :next;
            }
        }
        return false;
    }
    return true;
}

/// SHA-256 of a key file in hex, as shown when asking whether to trust it.
pub fn keyDigest(arena: Allocator, io: Io, path: []const u8) []const u8 {
    const text = readSmall(arena, io, path) orelse return "(unreadable)";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.allocPrint(arena, "{x}", .{&digest}) catch "?";
}

/// Looks for a repository under `root` (a mounted medium, or the `apks/<arch>`
/// directory itself). Null if the layout is not there.
pub fn repoAt(arena: Allocator, io: Io, root_in: []const u8, arch: []const u8) Allocator.Error!?Repo {
    const root = std.mem.trimEnd(u8, root_in, "/");
    const rels = [_][]const u8{
        try std.fmt.allocPrint(arena, "apks/{s}", .{arch}),
        try std.fmt.allocPrint(arena, "data/apks/{s}", .{arch}),
        "", // `root` is the apks/<arch> directory itself
    };
    for (rels) |rel| {
        const dir = if (rel.len == 0) try arena.dupe(u8, root) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, rel });
        const idx = indexIn(io, dir, arena) orelse continue;
        var repo: Repo = .{ .root = try arena.dupe(u8, root), .dir = dir, .rel_dir = rel, .index = idx };
        // Sets file.
        for (repo_set_files) |sf| {
            const sp = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, sf });
            if (readSmall(arena, io, sp)) |t| {
                repo.sets = try parseSets(arena, t);
                break;
            }
        }
        // Keys: next to the packages, or in keys/ of the medium (dkbuild discs).
        const key_dirs = [_][]const u8{
            dir,
            try std.fmt.allocPrint(arena, "{s}/keys", .{root}),
            try std.fmt.allocPrint(arena, "{s}/keys", .{dir}),
        };
        for (key_dirs) |kd| {
            var keys: std.ArrayList([]const u8) = .empty;
            var d = Io.Dir.cwd().openDir(io, kd, .{ .iterate = true }) catch continue;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                if ((e.kind == .file or e.kind == .sym_link) and std.mem.endsWith(u8, e.name, ".pub"))
                    try keys.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ kd, e.name }));
            }
            if (keys.items.len > 0) {
                std.mem.sort([]const u8, keys.items, {}, struct {
                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.lessThan(u8, a, b);
                    }
                }.lt);
                repo.key_dir = kd;
                repo.keys = keys.items;
                repo.keys_trusted = allTrusted(arena, io, keys.items, &trusted_key_dirs);
                break;
            }
        }
        return repo;
    }
    return null;
}

/// The repository to use: `explicit` (`--repo PATH`) must exist and hold the
/// layout; otherwise the first of `repo_mounts` that does. Null if none.
pub fn findRepo(arena: Allocator, io: Io, explicit: ?[]const u8, arch: []const u8) RepoError!?Repo {
    if (explicit) |path| {
        if (!isDir(io, path)) return error.RepoMissing;
        return (try repoAt(arena, io, path, arch)) orelse error.RepoNoLayout;
    }
    for (repo_mounts) |m| {
        if (!isDir(io, m)) continue;
        if (try repoAt(arena, io, m, arch)) |r| return r;
    }
    return null;
}

/// Where the key screen mounts removable media it looks at by itself, one directory per device.
pub const key_auto_root = "/run/dkinstall-keys";

/// Where public key files are looked for: mounted media, at the root and one level of sub-directories down
/// (/media/<label>/, /run/live/host/<device>/, where the live initramfs mounts the stick a Ventoy-booted .iso is on).
pub const key_roots = [_][]const u8{ "/mnt/cdrom", "/mnt/dkinstall-keys", "/mnt/repo", "/mnt/usb", "/media", "/run/media", "/run/live/host", key_auto_root };

/// A key file: `*.pub`, or in a `keys/` directory also `authorized_keys`.
fn isKeyFile(name: []const u8, in_keys_dir: bool) bool {
    return std.mem.endsWith(u8, name, ".pub") or (in_keys_dir and std.mem.eql(u8, name, "authorized_keys"));
}

/// Adds the key files directly in `dir` to `out`.
fn keyFilesIn(arena: Allocator, io: Io, dir: []const u8, in_keys_dir: bool, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!isKeyFile(e.name, in_keys_dir)) continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, e.name });
        // A link to a file counts; a directory named *.pub does not.
        const file = e.kind == .file or (e.kind == .sym_link and isFilePath(io, path));
        if (file) try out.append(arena, path);
    }
}

pub fn isFilePath(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// The key files on the media under `roots`. A medium is a root itself or a directory in one (a mount point);
/// its keys are the `*.pub` files at its top and in a `keys/` directory there. Sorted.
pub fn findPubFiles(arena: Allocator, io: Io, roots: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        var d = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer d.close(io);
        try keyFilesIn(arena, io, root, false, &out);
        try keyFilesIn(arena, io, try std.fmt.allocPrint(arena, "{s}/keys", .{root}), true, &out);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory or std.mem.eql(u8, e.name, "keys")) continue;
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, e.name });
            try keyFilesIn(arena, io, path, false, &out);
            try keyFilesIn(arena, io, try std.fmt.allocPrint(arena, "{s}/keys", .{path}), true, &out);
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.items;
}

/// Whether a medium mounted at `dir` has key files (at its top or in keys/).
pub fn hasKeyFiles(arena: Allocator, io: Io, dir: []const u8) Allocator.Error!bool {
    var out: std.ArrayList([]const u8) = .empty;
    try keyFilesIn(arena, io, dir, false, &out);
    try keyFilesIn(arena, io, try std.fmt.allocPrint(arena, "{s}/keys", .{dir}), true, &out);
    return out.items.len > 0;
}

/// The `mount` command for a medium: NTFS with the kernel's ntfs3 driver (as the live initramfs mounts the Ventoy
/// stick), everything else as `mount` finds it. `options` starts with "ro" or "rw".
pub fn mediumMountArgv(arena: Allocator, fstype: ?[]const u8, options: []const u8, dev: []const u8, mp: []const u8) Allocator.Error![]const []const u8 {
    const ntfs = if (fstype) |f| std.mem.eql(u8, f, "ntfs") else false;
    if (ntfs) return arena.dupe([]const u8, &.{ "mount", "-t", "ntfs3", "-o", options, dev, mp });
    return arena.dupe([]const u8, &.{ "mount", "-o", options, dev, mp });
}

/// A candidate on a drive that is plugged in and taken out (USB, an SD card, a disc), which the key screen may
/// mount by itself to look for keys. Internal drives are mounted only when the user asks.
pub fn removableTransport(t: ?[]const u8, kind: []const u8) bool {
    if (std.mem.eql(u8, kind, "rom")) return true;
    const tr = t orelse return false;
    return std.mem.eql(u8, tr, "usb") or std.mem.eql(u8, tr, "mmc");
}

/// A block device that might hold a repository: not the target disk, not the
/// live medium, not mounted, with a filesystem a medium would have.
pub const RepoCandidate = struct {
    path: []const u8,
    fstype: []const u8,
    label: ?[]const u8,
    size: u64,
    /// Of the drive it is on: "usb", "nvme", ...
    transport: ?[]const u8 = null,
    /// lsblk TYPE of that drive ("disk", "rom").
    kind: []const u8 = "disk",
};

fn mediumFs(fs: ?[]const u8) bool {
    const f = fs orelse return false;
    for ([_][]const u8{ "iso9660", "vfat", "ext4", "exfat", "ntfs" }) |m| if (std.mem.eql(u8, f, m)) return true;
    return false;
}

/// Lists the devices the user may be offered (`target_disk` is never one).
pub fn repoCandidates(arena: Allocator, p: Probe, target_disk: []const u8) Allocator.Error![]const RepoCandidate {
    var out: std.ArrayList(RepoCandidate) = .empty;
    for (p.disks) |d| {
        if (std.mem.eql(u8, d.name, target_disk) or std.mem.eql(u8, d.path, target_disk)) continue;
        if (std.mem.startsWith(u8, d.name, "zram") or std.mem.startsWith(u8, d.name, "ram") or std.mem.startsWith(u8, d.name, "loop")) continue;
        if (p.holdsLiveMedium(d)) continue;
        if (!d.mounted and mediumFs(d.fstype)) try out.append(arena, .{ .path = d.path, .fstype = d.fstype.?, .label = d.label, .size = d.size, .transport = d.transport, .kind = d.kind });
        for (d.partitions) |q| {
            if (q.mounted or !mediumFs(q.fstype)) continue;
            if (p.live_medium_source) |src| if (std.mem.eql(u8, src, q.path)) continue;
            try out.append(arena, .{ .path = q.path, .fstype = q.fstype.?, .label = q.label, .size = q.size, .transport = d.transport, .kind = d.kind });
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- lsblk

fn str(v: ?json.Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| if (s.len == 0) null else s,
        else => null,
    };
}

fn num(v: ?json.Value) u64 {
    const val = v orelse return 0;
    return switch (val) {
        .integer => |i| @intCast(i),
        .string => |s| std.fmt.parseInt(u64, s, 10) catch 0,
        else => 0,
    };
}

fn flag(v: ?json.Value) bool {
    const val = v orelse return false;
    return switch (val) {
        .bool => |b| b,
        .string => |s| std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "true"),
        .integer => |i| i != 0,
        else => false,
    };
}

fn hasMount(v: ?json.Value) bool {
    const val = v orelse return false;
    switch (val) {
        .array => |arr| {
            for (arr.items) |item| if (item == .string) return true;
            return false;
        },
        .string => return true,
        else => return false,
    }
}

fn hasChildren(obj: json.ObjectMap) bool {
    const ch = obj.get("children") orelse return false;
    return ch == .array and ch.array.items.len > 0;
}

fn trailingNumber(name: []const u8) u32 {
    var i = name.len;
    while (i > 0 and std.ascii.isDigit(name[i - 1])) i -= 1;
    return std.fmt.parseInt(u32, name[i..], 10) catch 0;
}

fn parsePartition(arena: Allocator, obj: json.ObjectMap) !Partition {
    const name = str(obj.get("name")) orelse return error.BadLsblk;
    const path = str(obj.get("path")) orelse try std.fmt.allocPrint(arena, "/dev/{s}", .{name});
    return .{
        .name = name,
        .path = path,
        .number = trailingNumber(name),
        .size = num(obj.get("size")),
        .fstype = str(obj.get("fstype")),
        .label = str(obj.get("label")),
        .uuid = str(obj.get("uuid")),
        .partuuid = str(obj.get("partuuid")),
        .parttype = str(obj.get("parttype")),
        // A holder on top of the partition (LUKS, LVM, RAID, device-mapper) uses it, mounted or not.
        .mounted = hasMount(obj.get("mountpoints")) or hasMount(obj.get("mountpoint")) or hasChildren(obj),
        .has_bootx64 = if (obj.get("has_bootx64")) |v| flag(v) else null,
        .has_windows_loader = if (obj.get("has_windows_loader")) |v| flag(v) else null,
        .ntfs_bytes = if (obj.get("ntfs_bytes")) |v| num(v) else null,
        .ntfs_min = if (obj.get("ntfs_min")) |v| num(v) else null,
        .ntfs_problem = if (str(obj.get("ntfs_problem"))) |s| std.meta.stringToEnum(NtfsProblem, s) else null,
    };
}

/// Parses `lsblk --json --bytes -o NAME,PATH,TYPE,SIZE,MODEL,TRAN,RO,PTTYPE,
/// FSTYPE,LABEL,UUID,PARTUUID,PARTTYPE,MOUNTPOINTS` output.
pub fn parseLsblk(arena: Allocator, text: []const u8) ![]Disk {
    const root = try json.parseFromSliceLeaky(json.Value, arena, text, .{});
    if (root != .object) return error.BadLsblk;
    const devs = root.object.get("blockdevices") orelse return error.BadLsblk;
    if (devs != .array) return error.BadLsblk;

    var disks: std.ArrayList(Disk) = .empty;
    for (devs.array.items) |dev| {
        if (dev != .object) continue;
        const o = dev.object;
        const name = str(o.get("name")) orelse continue;
        var parts: std.ArrayList(Partition) = .empty;
        // A child of the disk that is not a partition holds the whole disk.
        var held = false;
        if (o.get("children")) |ch| if (ch == .array) {
            for (ch.array.items) |c| {
                if (c != .object) continue;
                const ty = str(c.object.get("type")) orelse "part";
                if (!std.mem.eql(u8, ty, "part")) {
                    held = true;
                    continue;
                }
                try parts.append(arena, try parsePartition(arena, c.object));
            }
        };
        try disks.append(arena, .{
            .name = name,
            .path = str(o.get("path")) orelse try std.fmt.allocPrint(arena, "/dev/{s}", .{name}),
            .kind = str(o.get("type")) orelse "disk",
            .size = num(o.get("size")),
            .model = str(o.get("model")),
            .transport = str(o.get("tran")),
            .read_only = flag(o.get("ro")),
            .table = str(o.get("pttype")),
            .fstype = str(o.get("fstype")),
            .label = str(o.get("label")),
            .uuid = str(o.get("uuid")),
            .mounted = hasMount(o.get("mountpoints")) or held,
            .partitions = parts.items,
        });
    }
    return disks.items;
}

/// The largest 1 MiB aligned stretch no partition covers, from `sfdisk --json DISK`.
/// Null when there is none, or the output isn't a GPT table in sectors.
pub fn largestFree(arena: Allocator, text: []const u8) Allocator.Error!?Free {
    const root = json.parseFromSliceLeaky(json.Value, arena, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (root != .object) return null;
    const table = root.object.get("partitiontable") orelse return null;
    return freeIn(arena, table);
}

/// Takes the unused space, the sector size and where each partition starts from one disk's `sfdisk --json` table.
fn readTable(arena: Allocator, disk: *Disk, table: json.Value) Allocator.Error!void {
    disk.free = try freeIn(arena, table);
    if (table != .object) return;
    const t = table.object;
    if (t.get("sectorsize")) |v| if (num(v) > 0) {
        disk.sector_size = num(v);
    };
    const list = t.get("partitions") orelse return;
    if (list != .array) return;
    const parts = try arena.dupe(Partition, disk.partitions);
    for (list.array.items) |item| {
        if (item != .object) continue;
        const node = str(item.object.get("node")) orelse continue;
        for (parts) |*part| if (std.mem.eql(u8, part.path, node)) {
            part.start = num(item.object.get("start"));
        };
    }
    disk.partitions = parts;
}

fn freeIn(arena: Allocator, table: json.Value) Allocator.Error!?Free {
    if (table != .object) return null;
    const t = table.object;
    if (!std.mem.eql(u8, str(t.get("label")) orelse "", "gpt")) return null;
    if (!std.mem.eql(u8, str(t.get("unit")) orelse "", "sectors")) return null;
    const sector = if (t.get("sectorsize")) |v| num(v) else 512;
    if (sector == 0 or sector > MiB or MiB % sector != 0) return null;
    const first = num(t.get("firstlba"));
    const last = num(t.get("lastlba"));
    if (first == 0 or last <= first) return null;

    const Used = struct { start: u64, end: u64 };
    var used: std.ArrayList(Used) = .empty;
    if (t.get("partitions")) |list| {
        if (list != .array) return null;
        for (list.array.items) |item| {
            if (item != .object) return null;
            const start = num(item.object.get("start"));
            const size = num(item.object.get("size"));
            // A partition we can't place makes every "free" stretch a guess.
            if (start == 0 or size == 0) return null;
            try used.append(arena, .{ .start = start, .end = std.math.add(u64, start, size) catch return null });
        }
    }
    std.mem.sort(Used, used.items, {}, struct {
        fn lt(_: void, a: Used, b: Used) bool {
            return a.start < b.start;
        }
    }.lt);
    // The end of the usable area, as one more "partition".
    try used.append(arena, .{ .start = last +| 1, .end = last +| 1 });

    const unit = MiB / sector;
    var best: ?Free = null;
    var at = first;
    for (used.items) |u| {
        const start = std.mem.alignForward(u64, at, unit);
        const end = std.mem.alignBackward(u64, u.start, unit);
        if (end > start and (best == null or end - start > best.?.sectors)) {
            best = .{ .start = start, .sectors = end - start, .sector_size = sector };
        }
        at = @max(at, u.end);
    }
    return best;
}

/// Builds a Probe from a recorded fixture: a JSON object with the machine
/// facts and an embedded `lsblk` object (tests/probes/*.json).
pub fn fromFixture(arena: Allocator, text: []const u8) !Probe {
    const root = try json.parseFromSliceLeaky(json.Value, arena, text, .{});
    if (root != .object) return error.BadFixture;
    const o = root.object;
    const lsblk = o.get("lsblk") orelse return error.BadFixture;
    const lsblk_text = try json.Stringify.valueAlloc(arena, lsblk, .{});
    const fw_text = str(o.get("firmware")) orelse return error.BadFixture;
    return .{
        .firmware = if (std.mem.eql(u8, fw_text, "uefi")) .uefi else .bios,
        .efivars_rw = if (o.get("efivars_rw")) |v| flag(v) else false,
        .is_live = if (o.get("is_live")) |v| flag(v) else true,
        .secure_boot = if (o.get("secure_boot")) |v| flag(v) else null,
        .live_medium_source = str(o.get("live_medium_source")),
        .rootfs_size = if (o.get("rootfs_size")) |v| num(v) else null,
        .kernel = str(o.get("kernel")),
        .disks = try fixtureFree(arena, o.get("sfdisk"), try parseLsblk(arena, lsblk_text)),
        .services = try fixtureServices(arena, o.get("services")),
        .selinux = if (o.get("selinux")) |v| flag(v) else false,
        .luks = if (o.get("luks")) |v| flag(v) else false,
        .text_boot = if (o.get("text_boot")) |v| flag(v) else false,
        .zfs = if (o.get("zfs")) |v| flag(v) else false,
        .initramfs = if (o.get("initramfs")) |v| flag(v) else false,
        .live_user = str(o.get("live_user")) orelse "rescue",
        .accounts = try fixtureStrings(arena, o.get("accounts")),
        .net_ifaces = try fixtureIfaces(arena, o.get("net_ifaces")),
        .net_stack = if (str(o.get("net_stack"))) |t| (std.meta.stringToEnum(NetStack, t) orelse .none) else .none,
        .live_connections = try fixtureStrings(arena, o.get("live_connections")),
        .tools = try fixtureStrings(arena, o.get("tools")),
        .kernel_builtin = try fixtureStrings(arena, o.get("kernel_builtin")),
        .paths = try fixtureStrings(arena, o.get("paths")),
    };
}

/// `"sfdisk": {"sda": {...the partitiontable object...}}` in a fixture.
fn fixtureFree(arena: Allocator, v: ?json.Value, disks: []Disk) Allocator.Error![]const Disk {
    const val = v orelse return disks;
    if (val != .object) return disks;
    for (disks) |*d| if (val.object.get(d.name)) |t| try readTable(arena, d, t);
    return disks;
}

fn fixtureStrings(arena: Allocator, v: ?json.Value) ![]const []const u8 {
    const val = v orelse return &.{};
    if (val != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (val.array.items) |it| if (it == .string) try out.append(arena, it.string);
    return out.items;
}

fn fixtureIfaces(arena: Allocator, v: ?json.Value) ![]const NetIface {
    const val = v orelse return &.{};
    if (val != .array) return &.{};
    var out: std.ArrayList(NetIface) = .empty;
    for (val.array.items) |it| {
        if (it != .object) continue;
        const name = str(it.object.get("name")) orelse continue;
        try out.append(arena, .{ .name = name, .wireless = flag(it.object.get("wireless")) });
    }
    return out.items;
}

fn fixtureServices(arena: Allocator, v: ?json.Value) ![]const Service {
    const val = v orelse return &.{};
    if (val != .array) return &.{};
    var out: std.ArrayList(Service) = .empty;
    for (val.array.items) |it| {
        if (it != .object) continue;
        const o = it.object;
        const name = str(o.get("name")) orelse continue;
        if (inList(&hidden_services, name)) continue;
        try out.append(arena, .{
            .name = name,
            .label = str(o.get("label")) orelse "",
            .enabled = flag(o.get("enabled")),
            .in_usr = flag(o.get("in_usr")),
            .network = inList(&network_services, name),
            .core = inList(&core_services, name) or serialTty(name),
            .recommended = inList(&recommended_services, name),
            .missing_dep = str(o.get("missing_dep")),
            .preset = if (o.get("preset")) |x| flag(x) else null,
        });
    }
    return out.items;
}

// ---------------------------------------------------------------- live

/// Whether `route` (the text of /proc/net/route) has a default route that is up.
pub fn hasDefaultRoute(route: []const u8) bool {
    var lines = std.mem.splitScalar(u8, route, '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " \t");
        _ = f.next() orelse continue; // Iface
        const dest = f.next() orelse continue;
        _ = f.next() orelse continue; // Gateway
        const flags = f.next() orelse continue;
        const fl = std.fmt.parseInt(u32, flags, 16) catch continue;
        if (std.mem.eql(u8, dest, "00000000") and fl & 1 != 0) return true;
    }
    return false;
}

/// The live system has an IPv4 default route, so its own repositories can be reached. (A route
/// is not a connection, but a package fetch that fails only costs a warning.)
pub fn liveOnline(arena: Allocator, io: Io) bool {
    const text = readStreaming(arena, io, "/proc/net/route", 1 << 16) catch return false;
    return hasDefaultRoute(text);
}

/// The URL of the package sets next to an online repository: the first http(s) line of /etc/apk/repositories,
/// with its last path part (Packages.adb, APKINDEX.tar.gz) replaced by the sets file name. Null: no such line.
pub fn setsUrl(arena: Allocator, repositories: []const u8) Allocator.Error!?[]const u8 {
    var lines = std.mem.splitScalar(u8, repositories, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (!std.mem.startsWith(u8, line, "http://") and !std.mem.startsWith(u8, line, "https://")) continue;
        const slash = std.mem.lastIndexOfScalar(u8, line, '/') orelse continue;
        const last = line[slash + 1 ..];
        const dir = if (std.mem.indexOfScalar(u8, last, '.') != null) line[0..slash] else line;
        return try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), repo_set_files[0] });
    }
    return null;
}

/// The package sets published with the live system's online repository (empty when there is none, the
/// network does not answer in 15 seconds, or the file is not there). Fetched with curl, else wget.
pub fn onlineSets(arena: Allocator, io: Io) []const PackageSet {
    const repos = readStreaming(arena, io, "/etc/apk/repositories", 1 << 16) catch return &.{};
    const url = (setsUrl(arena, repos) catch return &.{}) orelse return &.{};
    const tries = [_][]const []const u8{
        &.{ "curl", "-fsSL", "-m", "15", url },
        &.{ "wget", "-q", "-T", "15", "-O", "-", url },
    };
    for (tries) |argv| {
        const r = std.process.run(arena, io, .{ .argv = argv, .stdout_limit = .limited(1 << 16) }) catch continue;
        if (!r.term.success()) continue;
        return parseSets(arena, r.stdout) catch &.{};
    }
    return &.{};
}

test "the sets file is looked for next to the first online repository" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    try std.testing.expectEqualStrings("https://repo.fenriros.dev/x86_64/packages-sets.txt", (try setsUrl(a, "# c\n/mnt/x/Packages.adb\nhttps://repo.fenriros.dev/x86_64/Packages.adb\n")).?);
    try std.testing.expectEqualStrings("http://h/r/packages-sets.txt", (try setsUrl(a, "http://h/r/\n")).?);
    try std.testing.expect((try setsUrl(a, "/mnt/cdrom/apks/x86_64/Packages.adb\n#https://x/Packages.adb\n")) == null);
}

test "a default route that is up means online" {
    const up = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\neth0\t00000000\t0100A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n";
    try std.testing.expect(hasDefaultRoute(up));
    const local = "Iface\tDestination\tGateway \tFlags\nlo\t0000A8C0\t00000000\t0001\n";
    try std.testing.expect(!hasDefaultRoute(local));
    const down = "Iface\tDestination\tGateway \tFlags\neth0\t00000000\t0100A8C0\t0002\n";
    try std.testing.expect(!hasDefaultRoute(down));
}

const lsblk_columns = "NAME,PATH,TYPE,SIZE,MODEL,TRAN,RO,PTTYPE,FSTYPE,LABEL,UUID,PARTUUID,PARTTYPE,MOUNTPOINTS";

/// Reads a whole file from the start to the end, never by position. `readFileAlloc` reads by
/// position, and for some /proc files (mounts, swaps) that returns nothing and no error.
pub fn readStreaming(arena: Allocator, io: Io, path: []const u8, limit: usize) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(arena, .limited(limit));
}

fn readSmall(arena: Allocator, io: Io, path: []const u8) ?[]u8 {
    return readStreaming(arena, io, path, 1 << 20) catch null;
}

/// Where the initrd mounts the system image, unchanged by the live session (docs/ISO-REQUIREMENTS.md).
const image_mount = "/run/live/rootfs";

/// The tree the new system is copied from, as far as it can be seen.
pub fn imageRoot(io: Io) []const u8 {
    return if (exists(io, image_mount ++ "/etc/passwd")) image_mount else "";
}

/// Whether the system at `root` has the time zone: true also when it has no zoneinfo at all
/// (nothing to check against). A directory such as `Europe` is not a zone.
pub fn zoneUsable(arena: Allocator, io: Io, root: []const u8, zone: []const u8) bool {
    const info = std.fmt.allocPrint(arena, "{s}/usr/share/zoneinfo", .{root}) catch return false;
    if (!isDir(io, info)) return true;
    const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ info, zone }) catch return false;
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// The time zone names of the system at `root` (files under /usr/share/zoneinfo, as `Europe/Berlin`), sorted. Empty
/// when it has no zoneinfo. The `posix` and `right` copies, and the table files (`zone.tab`, `tzdata.zi`), are not zones.
pub fn zoneList(arena: Allocator, io: Io, root: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const base = try std.fmt.allocPrint(arena, "{s}/usr/share/zoneinfo", .{root});
    try collectZones(arena, io, base, "", 0, &out);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.items;
}

fn collectZones(arena: Allocator, io: Io, base: []const u8, rel: []const u8, depth: u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (depth > 4) return;
    const dir_path = if (rel.len == 0) base else try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, rel });
    var d = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.name.len == 0 or e.name[0] == '.' or std.mem.indexOfScalar(u8, e.name, '.') != null) continue;
        if (depth == 0 and (std.mem.eql(u8, e.name, "posix") or std.mem.eql(u8, e.name, "right") or std.mem.eql(u8, e.name, "posixrules") or std.mem.eql(u8, e.name, "localtime") or std.mem.eql(u8, e.name, "Factory"))) continue;
        const name = if (rel.len == 0) try arena.dupe(u8, e.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, e.name });
        switch (e.kind) {
            .directory => try collectZones(arena, io, base, name, depth + 1, out),
            .file => try out.append(arena, name),
            .sym_link => {
                // A link to a zone is a zone; one to a directory is not.
                const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, name });
                const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
                if (st.kind == .file) try out.append(arena, name);
            },
            else => {},
        }
    }
}

fn readIn(arena: Allocator, io: Io, root: []const u8, path: []const u8) ?[]u8 {
    return readSmall(arena, io, std.fmt.allocPrint(arena, "{s}{s}", .{ root, path }) catch return null);
}

fn existsIn(arena: Allocator, io: Io, root: []const u8, path: []const u8) bool {
    return linkPresent(io, std.fmt.allocPrint(arena, "{s}{s}", .{ root, path }) catch return false);
}

fn linkPresent(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

/// Reads the running machine.
pub fn live(arena: Allocator, io: Io) !Probe {
    // lsblk reads the ids from udev's database, which lags behind a table that
    // was just written (cfdisk). No udevadm, or a failure: blkid fills in below.
    _ = std.process.run(arena, io, .{ .argv = &.{ "udevadm", "settle", "--timeout=30" } }) catch {};
    const lsblk = try std.process.run(arena, io, .{
        .argv = &.{ "lsblk", "--json", "--bytes", "-o", lsblk_columns },
    });
    if (!lsblk.term.success()) return error.LsblkFailed;

    var efivars_rw = false;
    var medium: ?[]const u8 = null;
    if (readSmall(arena, io, "/proc/self/mounts")) |mounts| {
        var lines = std.mem.splitScalar(u8, mounts, '\n');
        while (lines.next()) |line| {
            var f = std.mem.tokenizeScalar(u8, line, ' ');
            const src = f.next() orelse continue;
            const dst = f.next() orelse continue;
            _ = f.next();
            const opts = f.next() orelse continue;
            if (std.mem.eql(u8, dst, "/sys/firmware/efi/efivars")) {
                var o = std.mem.tokenizeScalar(u8, opts, ',');
                while (o.next()) |opt| if (std.mem.eql(u8, opt, "rw")) {
                    efivars_rw = true;
                };
            }
            if (std.mem.eql(u8, dst, "/run/live/medium")) medium = src;
        }
    }

    var rootfs_size: ?u64 = null;
    if (readSmall(arena, io, "/run/live/medium/live/rootfs.size")) |t| {
        rootfs_size = std.fmt.parseInt(u64, std.mem.trim(u8, t, " \n\r\t"), 10) catch null;
    }

    // What the new system will be is what the image holds, not what the live session made of
    // it. Without the image mount, the running system is the closest thing.
    const image = imageRoot(io);
    const services = try readServices(arena, io, image);
    const bad_service_defaults = try applyServiceDefaults(arena, io, image, services);
    const sfs = "/run/live/medium/live/rootfs.sfs";
    const is_live = exists(io, sfs);
    const kernel = if (is_live) findKernel(arena, io, sfs) else null;
    const kernels = try readKernels(arena, io, image);
    const firmware: Firmware = if (exists(io, "/sys/firmware/efi")) .uefi else .bios;
    return .{
        .firmware = firmware,
        .efivars_rw = efivars_rw,
        .secure_boot = if (readSmall(arena, io, secure_boot_var)) |t| windows.secureBootValue(t) else null,
        .is_live = is_live,
        .live_medium_source = medium,
        .rootfs_size = rootfs_size,
        .kernel = kernel,
        .kernels = kernels,
        .disks = try readNtfsSizes(arena, io, try findFree(arena, io, try checkEsps(arena, io, try fillMissingIds(arena, io, try parseLsblk(arena, lsblk.stdout))))),
        .live_user = liveUser(arena, io, image),
        .accounts = try readAccounts(arena, io, image),
        .services = services,
        .bad_service_defaults = bad_service_defaults,
        .selinux = existsIn(arena, io, image, "/etc/selinux/config"),
        .luks = existsIn(arena, io, image, "/usr/lib/dkinitramfs/hooks/pre-mount.d/30-luks") and hasProgram(arena, io, image, "dkinitramfs") and
            (existsIn(arena, io, image, "/usr/sbin/cryptsetup") or existsIn(arena, io, image, "/usr/bin/cryptsetup")),
        .initramfs = hasProgram(arena, io, image, "dkinitramfs"),
        .text_boot = existsIn(arena, io, image, "/usr/lib/dinit.d/text-boot") or existsIn(arena, io, image, "/etc/dinit.d/text-boot"),
        .zfs = existsIn(arena, io, image, "/usr/lib/dkinitramfs/hooks/pre-mount.d/40-zfs") and hasProgram(arena, io, image, "dkinitramfs") and
            existsIn(arena, io, image, "/usr/sbin/zpool") and (newestKernel(kernels, true) != null or hasZfsModule(arena, io, image, kernel)),
        .net_ifaces = try readNetIfaces(arena, io),
        .net_stack = detectStack(arena, io, image, services),
        .live_connections = try readConnections(arena, io),
        .tools = try liveTools(arena, io),
        .kernel_builtin = try kernelBuiltin(arena, io, image, kernel),
        .paths = try livePaths(arena, io),
    };
}

/// For each partition lsblk gave no PARTUUID, reads the disk itself with
/// `blkid -p` (needs root; without it the values stay missing).
fn fillMissingIds(arena: Allocator, io: Io, disks: []const Disk) ![]const Disk {
    const out = try arena.dupe(Disk, disks);
    for (out) |*disk| {
        const parts = try arena.dupe(Partition, disk.partitions);
        for (parts) |*part| {
            if (part.partuuid != null) continue;
            const r = std.process.run(arena, io, .{ .argv = &.{ "blkid", "-p", "-o", "export", part.path } }) catch continue;
            if (r.term.success()) applyBlkid(part, r.stdout);
        }
        disk.partitions = parts;
    }
    return out;
}

/// The filesystem size an NTFS boot sector records, or null if this isn't one.
pub fn ntfsSize(sector: []const u8) ?u64 {
    if (sector.len < 0x30 or !std.mem.eql(u8, sector[3..11], "NTFS    ")) return null;
    const bytes_per_sector = std.mem.readInt(u16, sector[0x0b..0x0d], .little);
    return std.math.mul(u64, std.mem.readInt(u64, sector[0x28..0x30], .little), bytes_per_sector) catch null;
}

/// The read-only checks on an NTFS partition: neither command writes to it. A tool that is not there leaves it
/// unknown.
fn checkNtfs(arena: Allocator, io: Io, part: *Partition) void {
    const probe = std.process.run(arena, io, .{ .argv = &.{ "ntfs-3g.probe", "--readwrite", part.path } }) catch return;
    if (probe.term != .exited) return;
    part.ntfs_problem = switch (probe.term.exited) {
        0 => null,
        14 => .hibernated,
        15 => .unclean,
        else => .unreadable,
    };
    if (part.ntfs_problem != null) return;
    const info = std.process.run(arena, io, .{ .argv = &.{ "ntfsresize", "--info", "--no-progress-bar", part.path } }) catch return;
    if (info.term.success()) {
        part.ntfs_min = ntfsMinimum(info.stdout);
    } else if (std.mem.indexOf(u8, info.stdout, "scheduled for check") != null or std.mem.indexOf(u8, info.stderr, "scheduled for check") != null) {
        part.ntfs_problem = .needs_check;
    } else part.ntfs_problem = .unreadable;
}

/// The size in `You might resize at N bytes`, from `ntfsresize --info`.
pub fn ntfsMinimum(text: []const u8) ?u64 {
    const before = "You might resize at ";
    const at = std.mem.indexOf(u8, text, before) orelse return null;
    const rest = text[at + before.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}

test "the smallest size ntfsresize reports" {
    try std.testing.expectEqual(@as(?u64, 11264000), ntfsMinimum("x\nYou might resize at 11264000 bytes or 12 MB (freeing 2136 MB).\n"));
    try std.testing.expect(ntfsMinimum("ERROR: Volume is scheduled for check.\n") == null);
}

/// Reads each partition's boot sector, whatever lsblk calls it: a cut-short NTFS may not be recognised.
fn readNtfsSizes(arena: Allocator, io: Io, disks: []const Disk) ![]const Disk {
    const out = try arena.dupe(Disk, disks);
    for (out) |*disk| {
        const parts = try arena.dupe(Partition, disk.partitions);
        for (parts) |*part| {
            var file = Io.Dir.cwd().openFile(io, part.path, .{}) catch continue;
            defer file.close(io);
            var sector: [512]u8 = undefined;
            const n = file.readPositionalAll(io, &sector, 0) catch continue;
            part.ntfs_bytes = ntfsSize(sector[0..n]);
            if (part.ntfs_bytes != null and !part.mounted and !part.ntfsCutShort()) checkNtfs(arena, io, part);
        }
        disk.partitions = parts;
    }
    return out;
}

test "the size in an NTFS boot sector, and a partition too small for it" {
    var sector: [512]u8 = @splat(0);
    try std.testing.expect(ntfsSize(&sector) == null);
    @memcpy(sector[3..11], "NTFS    ");
    std.mem.writeInt(u16, sector[0x0b..0x0d], 512, .little);
    std.mem.writeInt(u64, sector[0x28..0x30], 498302975, .little);
    var part: Partition = .{ .name = "sda3", .path = "/dev/sda3", .number = 3, .size = 150 << 30, .ntfs_bytes = ntfsSize(&sector) };
    try std.testing.expect(part.ntfsCutShort());
    part.size = 498302976 * 512;
    try std.testing.expect(!part.ntfsCutShort());
}

/// Asks `sfdisk` where each GPT disk has room.
fn findFree(arena: Allocator, io: Io, disks: []const Disk) ![]const Disk {
    const out = try arena.dupe(Disk, disks);
    for (out) |*disk| {
        if (!std.mem.eql(u8, disk.kind, "disk") or !std.mem.eql(u8, disk.table orelse "", "gpt")) continue;
        const r = std.process.run(arena, io, .{ .argv = &.{ "sfdisk", "--json", disk.path } }) catch continue;
        if (!r.term.success()) continue;
        const root = json.parseFromSliceLeaky(json.Value, arena, r.stdout, .{}) catch continue;
        if (root == .object) if (root.object.get("partitiontable")) |table| try readTable(arena, disk, table);
    }
    return out;
}

/// Where a FAT partition is mounted read-only to look at it.
const esp_check_dir = "/run/dkrescue-install/espcheck";

/// Looks on each unmounted FAT partition for `EFI/BOOT/BOOTX64.EFI` (SPEC.md 5.6) and for
/// Windows Boot Manager. On both firmware types: a BIOS boot can still erase a UEFI Windows.
/// One that can't be mounted (no root, a damaged filesystem) stays unknown, and the plan then
/// assumes the file is there.
fn checkEsps(arena: Allocator, io: Io, disks: []const Disk) ![]const Disk {
    const out = try arena.dupe(Disk, disks);
    for (out) |*disk| {
        const parts = try arena.dupe(Partition, disk.partitions);
        disk.partitions = parts;
        for (parts) |*part| {
            if (part.mounted or !std.mem.eql(u8, part.fstype orelse "", "vfat")) continue;
            Io.Dir.cwd().createDirPath(io, esp_check_dir) catch return out;
            const m = std.process.run(arena, io, .{ .argv = &.{ "mount", "-t", "vfat", "-o", "ro", part.path, esp_check_dir } }) catch continue;
            if (!m.term.success()) continue;
            part.has_bootx64 = hasFileCaseless(io, esp_check_dir, &.{ "EFI", "BOOT", "BOOTX64.EFI" });
            part.has_windows_loader = hasFileCaseless(io, esp_check_dir, &.{ "EFI", "Microsoft", "Boot", "bootmgfw.efi" });
            const u = std.process.run(arena, io, .{ .argv = &.{ "umount", esp_check_dir } }) catch return out;
            // Mounting over a mount that stayed would show the wrong partition.
            if (!u.term.success()) return out;
        }
    }
    return out;
}

/// Whether `names` exists below `root`, ignoring case as FAT firmware does. Null if a
/// directory can't be read.
pub fn hasFileCaseless(io: Io, root: []const u8, names: []const []const u8) ?bool {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    for (names, 0..) |want, n| {
        var it = dir.iterate();
        var buf: [256]u8 = undefined;
        const found: []const u8 = while (it.next(io) catch return null) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, want) and e.name.len <= buf.len) {
                @memcpy(buf[0..e.name.len], e.name);
                break buf[0..e.name.len];
            }
        } else return false;
        if (n + 1 == names.len) return true;
        const sub_dir = dir.openDir(io, found, .{ .iterate = true }) catch return null;
        dir.close(io);
        dir = sub_dir;
    }
    return false;
}

/// Fills the fields `part` lacks from `blkid -p -o export` output.
fn applyBlkid(part: *Partition, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const value = std.mem.trim(u8, line[eq + 1 ..], " \r");
        if (value.len == 0) continue;
        const field: *?[]const u8 = if (std.mem.eql(u8, key, "PART_ENTRY_UUID"))
            &part.partuuid
        else if (std.mem.eql(u8, key, "PART_ENTRY_TYPE"))
            &part.parttype
        else if (std.mem.eql(u8, key, "TYPE"))
            &part.fstype
        else if (std.mem.eql(u8, key, "UUID"))
            &part.uuid
        else
            continue;
        if (field.* == null) field.* = value;
    }
}

/// The optional programs (`fs.candidate_tools`) that are in PATH on the live disc.
fn liveTools(arena: Allocator, io: Io) ![]const []const u8 {
    const dirs = [_][]const u8{ "/usr/sbin", "/usr/bin", "/sbin", "/bin" };
    var out: std.ArrayList([]const u8) = .empty;
    for (fs_mod.candidate_tools ++ bl_mod.candidate_tools ++ @import("shrink.zig").candidate_tools) |tool| {
        for (dirs) |dir| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, tool });
            if (exists(io, path)) {
                try out.append(arena, tool);
                break;
            }
        }
    }
    return out.items;
}

/// The `bootloader.candidate_paths` that exist on the live disc.
fn livePaths(arena: Allocator, io: Io) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (bl_mod.candidate_paths) |path| if (exists(io, path)) try out.append(arena, path);
    return out.items;
}

/// Which of `fs.kernel_symbols` are `=y` in `/boot/config-<version>` of the live system
/// (the system image the new system is copied from has the same file). None if the
/// config is not there: nothing is then claimed to be built in.
/// In /usr/sbin (where the packages put the programs that run as root) or /usr/bin.
fn hasProgram(arena: Allocator, io: Io, root: []const u8, comptime name: []const u8) bool {
    return existsIn(arena, io, root, "/usr/sbin/" ++ name) or existsIn(arena, io, root, "/usr/bin/" ++ name);
}

test "a program in /usr/sbin or /usr/bin of the image is found" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(std.testing.io, "usr/sbin");
    try std.testing.expect(!hasProgram(arena, std.testing.io, root, "dkinitramfs"));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "usr/sbin/dkinitramfs", .data = "" });
    try std.testing.expect(hasProgram(arena, std.testing.io, root, "dkinitramfs"));
}

/// A kernel package of the system image, as its kernel-keep manifest (/usr/lib/kernel-keep/<package>.manifest)
/// names it.
pub const Kernel = struct {
    package: []const u8,
    /// `vmlinuz-...`, in /boot.
    image: []const u8,
    /// Its directory in /usr/lib/modules: the release dkinitramfs takes.
    release: []const u8,
    /// ZFS's module is built for it (/usr/lib/modules/<release>/extra/zfs.ko).
    zfs: bool = false,
};

/// The kernel of a kernel-keep manifest: its `boot/vmlinuz-...` line and its `usr/lib/modules/<release>/modules.dep` line.
pub fn parseManifest(package: []const u8, text: []const u8) ?Kernel {
    var image: ?[]const u8 = null;
    var release: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (std.mem.startsWith(u8, line, "boot/vmlinuz-") and std.mem.indexOfScalar(u8, line["boot/".len..], '/') == null) image = line["boot/".len..];
        const pre = "usr/lib/modules/";
        const post = "/modules.dep";
        if (std.mem.startsWith(u8, line, pre) and std.mem.endsWith(u8, line, post) and line.len > pre.len + post.len) {
            const r = line[pre.len .. line.len - post.len];
            if (std.mem.indexOfScalar(u8, r, '/') == null) release = r;
        }
    }
    return .{ .package = package, .image = image orelse return null, .release = release orelse return null };
}

/// The image's kernel packages (see `Kernel`). Images made before the manifests have none: the plan then goes by
/// `kernel` alone.
fn readKernels(arena: Allocator, io: Io, root: []const u8) ![]const Kernel {
    var out: std.ArrayList(Kernel) = .empty;
    const dir_path = try std.fmt.allocPrint(arena, "{s}/usr/lib/kernel-keep", .{root});
    var d = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".manifest")) continue;
        const text = readSmall(arena, io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, e.name })) orelse continue;
        var k = parseManifest(try arena.dupe(u8, e.name[0 .. e.name.len - ".manifest".len]), text) orelse continue;
        for ([_][]const u8{ "zfs.ko", "zfs.ko.zst", "zfs.ko.xz", "zfs.ko.gz" }) |name| {
            if (existsIn(arena, io, root, try std.fmt.allocPrint(arena, "/usr/lib/modules/{s}/extra/{s}", .{ k.release, name }))) k.zfs = true;
        }
        try out.append(arena, k);
    }
    return out.items;
}

/// The newest of `kernels`. With `zfs`, the newest that ZFS's module is built for; without, the newest that it is
/// not built for (a system without ZFS has zfs removed, and with it that kernel's modules), or any when every one is.
/// Kernels are compared by release, their module directory (7.4.0-FenrirOS, 7.3.11-FenrirOS-zfs), which carries
/// the whole version; the image's name may not (vmlinuz-7-FenrirOS was once made for 7.4), so it only decides when
/// a release is missing.
pub fn newestKernel(kernels: []const Kernel, zfs: bool) ?Kernel {
    var best: ?Kernel = null;
    for (kernels) |k| {
        if (zfs and !k.zfs) continue;
        if (best == null or kernelOrder(k, best.?) == .gt) best = k;
    }
    if (zfs) return best;
    var plain: ?Kernel = null;
    for (kernels) |k| {
        if (k.zfs) continue;
        if (plain == null or kernelOrder(k, plain.?) == .gt) plain = k;
    }
    return plain orelse best;
}

/// Newer or older: by release when both have one, else by image name.
pub fn kernelOrder(a: Kernel, b: Kernel) std.math.Order {
    if (a.release.len > 0 and b.release.len > 0) return versionOrder(a.release, b.release);
    return versionOrder(a.image, b.image);
}

/// The kernel package whose image is `image`, if a manifest names it.
pub fn kernelByImage(kernels: []const Kernel, image: []const u8) ?Kernel {
    for (kernels) |k| if (std.mem.eql(u8, k.image, image)) return k;
    return null;
}

/// Whether a module directory of the kernel's series (`vmlinuz-7.3-...` has `7.3.x-...`) holds `extra/zfs.ko`.
fn hasZfsModule(arena: Allocator, io: Io, root: []const u8, kernel: ?[]const u8) bool {
    const k = kernel orelse return false;
    if (!std.mem.startsWith(u8, k, "vmlinuz-")) return false;
    const rest = k["vmlinuz-".len..];
    const series = rest[0 .. std.mem.indexOfScalar(u8, rest, '-') orelse rest.len];
    const path = std.fmt.allocPrint(arena, "{s}/usr/lib/modules", .{root}) catch return false;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, series)) continue;
        // Not "7.30" for the series "7.3".
        if (e.name.len > series.len and std.ascii.isDigit(e.name[series.len])) continue;
        for ([_][]const u8{ "zfs.ko", "zfs.ko.zst", "zfs.ko.xz", "zfs.ko.gz" }) |name| {
            const module = std.fmt.allocPrint(arena, "/usr/lib/modules/{s}/extra/{s}", .{ e.name, name }) catch return false;
            if (existsIn(arena, io, root, module)) return true;
        }
    }
    return false;
}

fn kernelBuiltin(arena: Allocator, io: Io, root: []const u8, kernel: ?[]const u8) ![]const []const u8 {
    const k = kernel orelse return &.{};
    const prefix = "vmlinuz-";
    if (!std.mem.startsWith(u8, k, prefix)) return &.{};
    const path = try std.fmt.allocPrint(arena, "/boot/config-{s}", .{k[prefix.len..]});
    const text = readIn(arena, io, root, path) orelse return &.{};
    return builtinSymbols(arena, text);
}

/// The `fs.kernel_symbols` that a kernel config text has as `CONFIG_<name>=y`.
pub fn builtinSymbols(arena: Allocator, config: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (fs_mod.kernel_symbols) |sym| {
        const want = try std.fmt.allocPrint(arena, "CONFIG_{s}=y", .{sym});
        var lines = std.mem.splitScalar(u8, config, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, std.mem.trim(u8, line, " \r\t"), want)) {
                try out.append(arena, sym);
                break;
            }
        }
    }
    return out.items;
}

/// Finds the newest `boot/vmlinuz-*` inside the system image.
fn findKernel(arena: Allocator, io: Io, sfs: []const u8) ?[]const u8 {
    const r = std.process.run(arena, io, .{ .argv = &.{ "unsquashfs", "-l", sfs } }) catch return null;
    if (!r.term.success()) return null;
    return pickKernel(r.stdout);
}

/// The newest kernel in an `unsquashfs -l` listing, by version number. Backup copies are skipped.
pub fn pickKernel(listing: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    next: while (lines.next()) |line| {
        const marker = "/boot/vmlinuz-";
        const i = std.mem.indexOf(u8, line, marker) orelse continue;
        const name = line[i + "/boot/".len ..];
        if (std.mem.indexOfScalar(u8, name, '/') != null) continue;
        for ([_][]const u8{ ".old", ".bak", ".orig", ".dpkg-old", "~" }) |suffix| {
            if (std.mem.endsWith(u8, name, suffix)) continue :next;
        }
        if (best == null or versionOrder(name, best.?) == .gt) best = name;
    }
    return best;
}

/// Compares names with runs of digits taken as numbers (6.12 is newer than 6.9). A release
/// candidate is older than its release.
fn versionOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const si = i;
            const sj = j;
            while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
            while (j < b.len and std.ascii.isDigit(b[j])) j += 1;
            const x = std.mem.trimStart(u8, a[si..i], "0");
            const y = std.mem.trimStart(u8, b[sj..j], "0");
            if (x.len != y.len) return std.math.order(x.len, y.len);
            const o = std.mem.order(u8, x, y);
            if (o != .eq) return o;
        } else {
            if (a[i] != b[j]) {
                if (std.mem.startsWith(u8, a[i..], "-rc")) return .lt;
                if (std.mem.startsWith(u8, b[j..], "-rc")) return .gt;
                return std.math.order(a[i], b[j]);
            }
            i += 1;
            j += 1;
        }
    }
    if (std.mem.startsWith(u8, a[i..], "-rc")) return .lt;
    if (std.mem.startsWith(u8, b[j..], "-rc")) return .gt;
    return std.math.order(a.len - i, b.len - j);
}

// ---------------------------------------------------------------- tests

test "min sizes" {
    // 3 GiB image -> 3.75 GiB + 0.5 GiB = 4.25 -> 5 GiB
    try std.testing.expectEqual(5 * GiB, minDiskSize(3 * GiB));
    // The automatic layout's ESP: 512 MiB on a small disk, 1 GiB on a big one, with or without a /boot.
    for ([_]bool{ false, true }) |boot| {
        try std.testing.expectEqual(@as(u64, 512), autoEspMiB(16 * GiB, 3 * GiB, boot));
        try std.testing.expectEqual(@as(u64, 512), autoEspMiB(32 * GiB - 1, null, boot));
        try std.testing.expectEqual(@as(u64, 1024), autoEspMiB(32 * GiB, 3 * GiB, boot));
        try std.testing.expectEqual(@as(u64, 1024), autoEspMiB(500 * GiB, 20 * GiB, boot));
    }
    // A big image on a disk just big enough for it keeps 512 MiB (minimum 38 GiB; with /boot 40 GiB).
    try std.testing.expectEqual(@as(u64, 512), autoEspMiB(38 * GiB, 30 * GiB, false));
    try std.testing.expectEqual(@as(u64, 1024), autoEspMiB(39 * GiB, 30 * GiB, false));
    try std.testing.expectEqual(@as(u64, 512), autoEspMiB(40 * GiB, 30 * GiB, true));
    try std.testing.expectEqual(5 * GiB - 512 * MiB, minRootSize(3 * GiB));
}

test "applyBlkid fills only what lsblk left out" {
    var part: Partition = .{ .name = "sda2", .path = "/dev/sda2", .number = 2, .size = 1, .fstype = "vfat" };
    applyBlkid(&part,
        \\DEVNAME=/dev/sda2
        \\UUID=ABCD-1234
        \\TYPE=ext4
        \\PART_ENTRY_UUID=1a2b3c4d-02
        \\PART_ENTRY_TYPE=0xef
        \\
    );
    try std.testing.expectEqualStrings("1a2b3c4d-02", part.partuuid.?);
    try std.testing.expectEqualStrings("0xef", part.parttype.?);
    try std.testing.expectEqualStrings("ABCD-1234", part.uuid.?);
    try std.testing.expectEqualStrings("vfat", part.fstype.?);
}

test "parseLsblk reads nested partitions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const disks = try parseLsblk(arena_state.allocator(),
        \\{"blockdevices":[{"name":"sda","path":"/dev/sda","type":"disk","size":1000,"ro":false,
        \\ "pttype":"gpt","mountpoints":[null],"children":[
        \\ {"name":"sda1","path":"/dev/sda1","type":"part","size":500,"fstype":"ntfs","label":"Windows",
        \\  "mountpoints":["/mnt"]}]}]}
    );
    try std.testing.expectEqual(@as(usize, 1), disks.len);
    try std.testing.expectEqualStrings("gpt", disks[0].table.?);
    try std.testing.expect(!disks[0].mounted);
    try std.testing.expectEqual(@as(u32, 1), disks[0].partitions[0].number);
    try std.testing.expect(disks[0].partitions[0].mounted);
    try std.testing.expectEqualStrings("Windows", disks[0].partitions[0].label.?);
}

test "the live user is the first ordinary login" {
    try std.testing.expectEqualStrings("live", firstOrdinaryUser("root:x:0:0::/root:/bin/sh\ngreetd:x:995:995::/var/lib/greetd:/bin/nologin\nlive:x:1000:1000::/home/live:/bin/bash\n").?);
    try std.testing.expect(firstOrdinaryUser("root:x:0:0::/root:/bin/sh\nnobody:x:65534:65534::/:/bin/false\n") == null);
}

test "a service whose dependency is not in the image is detected" {
    const svcs = [_]Service{ .{ .name = "dbus" }, .{ .name = "cupsd" } };
    try std.testing.expectEqualStrings("avahi-daemon", missingDependency("type = process\ndepends-on: dbus\ndepends-on: avahi-daemon\n", &svcs).?);
    try std.testing.expect(missingDependency("depends-on = dbus\nwaits-for: cupsd\nafter: nothing\n", &svcs) == null);
}

test "files in /proc are read whole" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const mounts = readSmall(st.allocator(), std.testing.io, "/proc/self/mounts").?;
    try std.testing.expect(std.mem.indexOf(u8, mounts, " /proc ") != null);
}

test "builtinSymbols finds =y, not =m or unset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const syms = try builtinSymbols(a, "CONFIG_EXT4_FS=y\nCONFIG_BTRFS_FS=y\nCONFIG_XFS_FS=m\n# CONFIG_F2FS_FS is not set\n");
    try std.testing.expectEqual(@as(usize, 1), syms.len);
    try std.testing.expectEqualStrings("BTRFS_FS", syms[0]);
    const none = try builtinSymbols(a, "CONFIG_BTRFS_FS=m\n");
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "a disk used through LUKS, LVM or RAID is in use" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const disks = try parseLsblk(st.allocator(),
        \\{"blockdevices":[
        \\{"name":"sda","type":"disk","size":1,"children":[{"name":"sda1","type":"part","size":1,
        \\  "children":[{"name":"home","type":"crypt","mountpoints":["/mnt/home"]}]}]},
        \\{"name":"sdb","type":"disk","size":1,"children":[{"name":"sdb1","type":"part","size":1,
        \\  "children":[{"name":"md0","type":"raid1","mountpoints":[null]}]}]},
        \\{"name":"sdc","type":"disk","size":1,"children":[{"name":"vg-root","type":"lvm","mountpoints":["/x"]}]},
        \\{"name":"sdd","type":"disk","size":1,"children":[{"name":"sdd1","type":"part","size":1,"mountpoints":[null]}]}]}
    );
    const p: Probe = .{ .firmware = .uefi, .efivars_rw = true, .is_live = true, .live_medium_source = null, .rootfs_size = null, .kernel = null, .disks = disks };
    for (disks[0..3]) |d| try std.testing.expectEqual(@as(?Ineligible, .mounted), ineligible(p, d, false));
    try std.testing.expectEqual(@as(?Ineligible, null), ineligible(p, disks[3], false));
}

test "BOOTX64.EFI is found whatever its case, and its absence is known" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", st.allocator());
    const want = [_][]const u8{ "EFI", "BOOT", "BOOTX64.EFI" };
    try std.testing.expectEqual(@as(?bool, false), hasFileCaseless(std.testing.io, root, &want));
    try tmp.dir.createDirPath(std.testing.io, "efi/Boot");
    try std.testing.expectEqual(@as(?bool, false), hasFileCaseless(std.testing.io, root, &want));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "efi/Boot/bootx64.efi", .data = "x" });
    try std.testing.expectEqual(@as(?bool, true), hasFileCaseless(std.testing.io, root, &want));
    try std.testing.expectEqual(@as(?bool, null), hasFileCaseless(std.testing.io, "/nonexistent-dk", &want));
}

test "kernel-keep manifests: the kernel image and its module directory; the newest, and the newest for ZFS" {
    const z = parseManifest("linux-zfs", "boot/vmlinuz-7.3-FenrirOS-zfs\nboot/System.map-7.3-FenrirOS-zfs\nboot/config-7.3-FenrirOS-zfs\nusr/lib/modules/7.3.11-FenrirOS-zfs/modules.dep\n").?;
    try std.testing.expectEqualStrings("vmlinuz-7.3-FenrirOS-zfs", z.image);
    try std.testing.expectEqualStrings("7.3.11-FenrirOS-zfs", z.release);
    try std.testing.expect(parseManifest("x", "boot/vmlinuz-7.4-FenrirOS\n") == null);
    try std.testing.expect(parseManifest("x", "usr/lib/modules/7.4.0-FenrirOS/modules.dep\n") == null);
    var zk = z;
    zk.zfs = true;
    const l = parseManifest("linux", "boot/vmlinuz-7.10-FenrirOS\nusr/lib/modules/7.10.0-FenrirOS/modules.dep").?;
    const ks = [_]Kernel{ zk, l };
    try std.testing.expectEqualStrings("linux", newestKernel(&ks, false).?.package);
    try std.testing.expectEqualStrings("linux-zfs", newestKernel(&ks, true).?.package);
    try std.testing.expect(newestKernel(&.{l}, true) == null);
    try std.testing.expectEqualStrings("7.10.0-FenrirOS", kernelByImage(&ks, "vmlinuz-7.10-FenrirOS").?.release);
}

test "kernels are ranked by release, not by image name" {
    // linux 7.4-r1 once installed its image as vmlinuz-7-FenrirOS: by name it looks older than 7.3.
    const l: Kernel = .{ .package = "linux", .image = "vmlinuz-7-FenrirOS", .release = "7.4.0-FenrirOS" };
    const z: Kernel = .{ .package = "linux-zfs", .image = "vmlinuz-7.3-FenrirOS-zfs", .release = "7.3.11-FenrirOS-zfs", .zfs = true };
    for ([_][2]Kernel{ .{ l, z }, .{ z, l } }) |ks| {
        try std.testing.expectEqualStrings("linux", newestKernel(&ks, false).?.package);
        try std.testing.expectEqualStrings("linux-zfs", newestKernel(&ks, true).?.package);
    }
    // Without ZFS a kernel built for it is taken only when there is no other, even if it is the newest.
    const z8: Kernel = .{ .package = "linux-zfs", .image = "vmlinuz-7.8-FenrirOS-zfs", .release = "7.8.1-FenrirOS-zfs", .zfs = true };
    try std.testing.expectEqualStrings("linux", newestKernel(&.{ z8, l }, false).?.package);
    try std.testing.expectEqualStrings("linux-zfs", newestKernel(&.{z8}, false).?.package);
    // No release: the image name decides.
    try std.testing.expectEqual(std.math.Order.gt, kernelOrder(.{ .package = "a", .image = "vmlinuz-7.10", .release = "" }, .{ .package = "b", .image = "vmlinuz-7.9", .release = "7.9.0" }));
}

test "the newest kernel is picked by version, not by string order" {
    const pick = struct {
        fn f(comptime names: []const []const u8) []const u8 {
            comptime var listing: []const u8 = "";
            inline for (names) |n| listing = listing ++ "squashfs-root/boot/" ++ n ++ "\n";
            return pickKernel(listing).?;
        }
    }.f;
    try std.testing.expectEqualStrings("vmlinuz-6.12.8", pick(&.{ "vmlinuz-6.9.1", "vmlinuz-6.12.8", "vmlinuz-6.12.7" }));
    try std.testing.expectEqualStrings("vmlinuz-6.12", pick(&.{ "vmlinuz-6.12", "vmlinuz-6.12.old", "vmlinuz-6.13.bak" }));
    try std.testing.expectEqualStrings("vmlinuz-6.13", pick(&.{ "vmlinuz-6.13-rc2", "vmlinuz-6.13" }));
    try std.testing.expectEqualStrings("vmlinuz-6.19-dkrescue", pick(&.{ "vmlinuz-6.19-dkrescue", "vmlinuz-6.2-dkrescue" }));
    try std.testing.expect(pickKernel("squashfs-root/boot/config-6.1\n") == null);
}

test "services and accounts are read from the image tree given" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "etc/dinit.d/boot.d");
    try tmp.dir.createDirPath(io, "usr/lib/dinit.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/dinit.d/dk-test-sshd", .data = "type = process\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "usr/lib/dinit.d/dk-test-cups", .data = "type = process\n" });
    // An absolute link, as the image has for /usr/lib services: it points inside the image.
    try tmp.dir.symLink(io, "/usr/lib/dinit.d/dk-test-cups", "etc/dinit.d/boot.d/dk-test-cups", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/passwd", .data = "root:x:0:0::/root:/bin/sh\nimg:x:1000:1000::/home/img:/bin/sh\n" });
    const sv = try readServices(arena, io, root);
    try std.testing.expectEqual(@as(usize, 2), sv.len);
    try std.testing.expect(findService(sv, "dk-test-cups").?.enabled);
    try std.testing.expect(!findService(sv, "dk-test-sshd").?.enabled);
    try std.testing.expectEqualStrings("img", liveUser(arena, io, root));
    // No services.d drop-ins: boot.d alone decides, as before.
    try std.testing.expectEqual(@as(usize, 0), (try applyServiceDefaults(arena, io, root, sv)).len);
    for (sv) |s| try std.testing.expect(s.preset == null and s.wanted() == s.enabled);
}

test "services.d drop-ins: the image's files win, and unusable requests are ignored" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "usr/lib/dkinstaller/services.d");
    try tmp.dir.createDirPath(io, "etc/dkinstaller/services.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "usr/lib/dkinstaller/services.d/50-dkconsole.toml", .data =
        \\[services]
        \\enable = ["dktty2", "dktty3", "dktty4", "not-in-the-image"]
        \\disable = ["tty2", "tty3", "tty4", "udevd"]
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/dkinstaller/services.d/10-image.toml", .data = "[services]\ndisable = [\"dktty4\"]\nenable = [\"tty4\"]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/dkinstaller/services.d/90-broken.toml", .data = "[service]\n" });
    var svcs = [_]Service{
        .{ .name = "dktty2" },
        .{ .name = "dktty3", .missing_dep = "gone" },
        .{ .name = "dktty4" },
        .{ .name = "tty2", .enabled = true },
        .{ .name = "tty3", .enabled = true },
        .{ .name = "tty4", .enabled = true },
        .{ .name = "udevd", .enabled = true, .core = true },
    };
    const bad = try applyServiceDefaults(arena, io, root, &svcs);
    const want = [_]bool{ true, false, false, false, true, true, true };
    for (svcs, want) |sv, w| try std.testing.expectEqual(w, sv.wanted());
    try std.testing.expectEqual(@as(usize, 1), bad.len);
    try std.testing.expect(std.mem.indexOf(u8, bad[0], "90-broken.toml") != null);
}

test "a medium's key is trusted only when the system already has the same key" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const key = [_][]const u8{"tests/repos/with-sets/keys/fenriros.pub"};
    try std.testing.expect(allTrusted(arena, std.testing.io, &key, &.{"tests/repos/with-sets/keys"}));
    try std.testing.expect(!allTrusted(arena, std.testing.io, &key, &.{ "tests/keys", "/nonexistent-dk" }));
    try std.testing.expectEqual(@as(usize, 64), keyDigest(arena, std.testing.io, key[0]).len);
}

test "a missing dependency is found through the services in between, cycles included" {
    var svcs = [_]Service{ .{ .name = "a" }, .{ .name = "b" }, .{ .name = "c" }, .{ .name = "d" } };
    markMissingDependencies(&svcs, &.{ "depends-on: b\n", "waits-for: c\ndepends-on: a\n", "depends-ms = gone\n", "depends-on: d\n" });
    for (svcs[0..3]) |s| try std.testing.expectEqualStrings("gone", s.missing_dep.?);
    try std.testing.expect(svcs[3].missing_dep == null);
}

test "a zone must be a file in the image's zoneinfo, when it has one" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.testing.expect(zoneUsable(arena, io, root, "Europe/Nowhere"));
    try tmp.dir.createDirPath(io, "usr/share/zoneinfo/Europe");
    try tmp.dir.writeFile(io, .{ .sub_path = "usr/share/zoneinfo/Europe/Berlin", .data = "x" });
    try std.testing.expect(zoneUsable(arena, io, root, "Europe/Berlin"));
    try std.testing.expect(!zoneUsable(arena, io, root, "Europe/Nowhere"));
    try std.testing.expect(!zoneUsable(arena, io, root, "Europe"));
}

test "the zone list: zones with their region, no tables, no posix or right copies" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.testing.expectEqual(@as(usize, 0), (try zoneList(arena, io, root)).len);
    try tmp.dir.createDirPath(io, "usr/share/zoneinfo/Europe");
    try tmp.dir.createDirPath(io, "usr/share/zoneinfo/America/Argentina");
    try tmp.dir.createDirPath(io, "usr/share/zoneinfo/posix/Europe");
    for ([_][]const u8{ "UTC", "Europe/Berlin", "America/Argentina/Salta", "America/New_York", "zone.tab", "tzdata.zi", "posix/Europe/Berlin" }) |f|
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "usr/share/zoneinfo/{s}", .{f}), .data = "x" });
    const zones = try zoneList(arena, io, root);
    try std.testing.expectEqual(@as(usize, 4), zones.len);
    try std.testing.expectEqualStrings("America/Argentina/Salta", zones[0]);
    try std.testing.expectEqualStrings("America/New_York", zones[1]);
    try std.testing.expectEqualStrings("Europe/Berlin", zones[2]);
    try std.testing.expectEqualStrings("UTC", zones[3]);
}

test "the largest free stretch of a GPT disk, aligned, whatever the table's order" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    // As `sfdisk --json` prints a Windows layout with room before the recovery partition.
    const t =
        \\{"partitiontable": {"label": "gpt", "unit": "sectors", "firstlba": 2048, "lastlba": 41943006, "sectorsize": 512,
        \\ "partitions": [{"start": 33554432, "size": 1433600}, {"start": 2048, "size": 204800},
        \\                {"start": 206848, "size": 32768}, {"start": 239616, "size": 12582913}]}}
    ;
    const f = (try largestFree(a, t)).?;
    try std.testing.expectEqual(@as(u64, 12824576), f.start); // the next MiB after an odd end
    try std.testing.expectEqual(@as(u64, 33554432 - 12824576), f.sectors);
    // A full disk, an MBR disk and a partition without a place give nothing.
    try std.testing.expect(try largestFree(a, "{\"partitiontable\": {\"label\": \"gpt\", \"unit\": \"sectors\", \"firstlba\": 2048, \"lastlba\": 4095, \"partitions\": [{\"start\": 2048, \"size\": 2048}]}}") == null);
    try std.testing.expect(try largestFree(a, "{\"partitiontable\": {\"label\": \"dos\", \"unit\": \"sectors\"}}") == null);
    try std.testing.expect(try largestFree(a, "{\"partitiontable\": {\"label\": \"gpt\", \"unit\": \"sectors\", \"firstlba\": 2048, \"lastlba\": 999999, \"partitions\": [{\"size\": 2048}]}}") == null);
    // 4096-byte sectors: aligned to 256 of them.
    const big = (try largestFree(a, "{\"partitiontable\": {\"label\": \"gpt\", \"unit\": \"sectors\", \"firstlba\": 6, \"lastlba\": 100000, \"sectorsize\": 4096}}")).?;
    try std.testing.expectEqual(@as(u64, 256), big.start);
}

test "key files: a medium's top and its keys/ folder, at a root and one directory down" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // root/*.pub; dev1 (as /run/live/host/sdb1) with keys/; dev2 with an empty keys/; deeper and wrong files.
    for ([_][]const u8{ "dev1/keys", "dev2/keys", "dev3/deep/keys", "keys", "dev4/x.pub" }) |d| try tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "top.pub", "notes.txt", "keys/authorized_keys", "keys/b.pub", "dev1/keys/laptop.pub", "dev1/keys/authorized_keys", "dev1/keys/readme", "dev1/stick.pub", "dev1/authorized_keys", "dev3/deep/keys/too-deep.pub" }) |f|
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
    const found = try findPubFiles(arena, io, &.{root});
    const want = [_][]const u8{ "dev1/keys/authorized_keys", "dev1/keys/laptop.pub", "dev1/stick.pub", "keys/authorized_keys", "keys/b.pub", "top.pub" };
    try std.testing.expectEqual(want.len, found.len);
    for (want, found) |w, f| try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, w }), f);
    try std.testing.expect(try hasKeyFiles(arena, io, try std.fmt.allocPrint(arena, "{s}/dev1", .{root})));
    try std.testing.expect(!try hasKeyFiles(arena, io, try std.fmt.allocPrint(arena, "{s}/dev2", .{root})));
    // The live init's mounts are looked at, and the key screens' own.
    for ([_][]const u8{ "/run/live/host", key_auto_root }) |r| {
        try std.testing.expect(for (key_roots) |k| {
            if (std.mem.eql(u8, k, r)) break true;
        } else false);
    }
}

test "media mounts: NTFS with ntfs3, removable drives only" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const n = try mediumMountArgv(arena, "ntfs", "ro", "/dev/sdb1", "/run/dkinstall-keys/sdb1");
    try std.testing.expectEqualStrings("ntfs3", n[2]);
    try std.testing.expectEqual(@as(usize, 7), n.len);
    try std.testing.expectEqual(@as(usize, 5), (try mediumMountArgv(arena, "vfat", "ro", "/dev/sdb1", "/m")).len);
    try std.testing.expect(mediumFs("ntfs"));
    try std.testing.expect(removableTransport("usb", "disk") and removableTransport("mmc", "disk") and removableTransport(null, "rom"));
    try std.testing.expect(!removableTransport("nvme", "disk") and !removableTransport(null, "disk"));
}
