//! Pure: turns probe data and answers into an ordered list of steps, or a
//! refusal. No I/O. Implements SPEC.md 5.2-5.6, 6.2 and 6.3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const probe_mod = @import("probe.zig");
const answers_mod = @import("answers.zig");
const shrink_mod = @import("shrink.zig");
const files = @import("files.zig");
const fs_mod = @import("fs.zig");
const mounts_mod = @import("mounts.zig");
const bl_mod = @import("bootloader.zig");
const windows = @import("windows.zig");

const Probe = probe_mod.Probe;
const Disk = probe_mod.Disk;
const Partition = probe_mod.Partition;
const Answers = answers_mod.Answers;

/// The largest partition the installer will retype as BIOS boot (SPEC.md 5.3.3).
pub const bios_boot_max_size: u64 = 16 * 1024 * 1024;

/// Whether `q` may be retyped as the BIOS boot partition: its contents are overwritten, so only
/// a small partition with no filesystem qualifies.
pub fn biosBootCandidate(q: Partition) bool {
    if (windows.partitionSign(q) != null or windows.isReserved(q)) return false;
    return q.size >= 1024 * 1024 and q.size <= bios_boot_max_size and q.fstype == null;
}

/// Where the target root is mounted while installing.
pub const target = "/run/dkrescue-install/target";
/// On the live system: text for the installed system's /etc/issue, when the image has one.
const target_issue = "/etc/dkinstaller/target-issue";
/// The same for the installed system's /etc/apk/repositories.
const target_repositories = "/etc/dkinstaller/target-repositories";
/// The install log while installing (SPEC.md 6.4).
pub const log_path = "/run/dkrescue-install/install.log";
/// Where the log is copied to on the target before it is unmounted.
pub const target_log = target ++ "/var/log/fenriros-install.log";
/// The summary screen as text, kept next to the log.
pub const target_summary = target ++ "/var/log/fenriros-install-summary.txt";
/// The description of the step that copies the log; the summary file is written just before it.
pub const copy_log_desc = "Copy the install log to the new system";
/// Where the system image lives on the live medium.
pub const rootfs_sfs = "/run/live/medium/live/rootfs.sfs";

const MiB: u64 = 1024 * 1024;

/// Programs the live disc must have (SPEC.md 6.3), checked before the first
/// screen. `cfdisk` is only needed for manual partitioning.
pub const required_programs = [_][]const u8{
    "lsblk",     "blkid",      "wipefs",   "sfdisk",  "mount",   "umount", "mkfs.ext4",
    "mkfs.vfat", "unsquashfs", "chpasswd", "useradd", "userdel", "visudo", "dklilo",
};

/// A command, run directly with no shell.
pub const Command = struct {
    argv: []const []const u8,
    /// Fed to the command's standard input.
    stdin: ?[]const u8 = null,
    /// Never shown or logged (passwords).
    secret_stdin: bool = false,
};

/// A file written with its full contents.
pub const FileWrite = struct {
    path: []const u8,
    contents: []const u8,
    mode: u32 = 0o644,
    /// Never shown or logged (WiFi passphrases).
    secret: bool = false,
};

/// What a step does.
pub const Action = union(enum) {
    command: Command,
    write_file: FileWrite,
    /// A shell in the target for configuring by hand (chroot, with /proc /sys
    /// /dev /run bound in). Interactive: unattended runs skip it.
    shell,
    /// Does nothing; only says something in the dry run and the log.
    note,
};

/// A step that runs only when the system looks a certain way at the time it
/// would run (the plan is made before the target exists). Empty: always runs.
pub const Condition = struct {
    /// Every one of these paths must exist.
    exists: []const []const u8 = &.{},
    /// At least one of these must exist (when the list is not empty).
    any_of: []const []const u8 = &.{},
    /// None of these may exist.
    none_of: []const []const u8 = &.{},

    pub fn isEmpty(self: Condition) bool {
        return self.exists.len == 0 and self.any_of.len == 0 and self.none_of.len == 0;
    }
};

/// One thing the installer does. Everything done to the target is a Step.
pub const Step = struct {
    desc: []const u8,
    action: Action,
    /// Skipped silently (only the log says so) unless this holds when it is reached.
    when: Condition = .{},
    /// A failure is a warning: the install goes on (the user is asked first
    /// when the screens run it) and the final screen and log report it.
    soft: bool = false,
};

/// A partition mounted besides the root and the ESP (SPEC.md 5.3.5).
pub const Extra = struct {
    dev: []const u8,
    at: []const u8,
    /// FAT has no owners or SELinux labels.
    fat: bool = false,
    /// Not formatted: what is on it stays, so the copy and the labelling leave it alone.
    kept: bool = false,
    /// The options that were asked for; the install mounts it with them too (`subvol=` decides what is seen).
    options: ?[]const u8 = null,
};

/// Added to asked-for options when the installer mounts with them: it has to write there, whatever fstab will say.
pub const install_mount_flags = ",rw,exec,suid,dev";

/// The ordered steps, and every program they run.
pub const Plan = struct {
    /// How the disk is used, for the confirmations' wording.
    partitioning: answers_mod.Partitioning = .auto,
    steps: []const Step,
    /// Unique program names used by the steps (SPEC.md 6.3).
    programs: []const []const u8,
    /// What the install mounts at `target`, so the final screen can mount it
    /// again for a shell in the installed system.
    root_dev: []const u8 = "",
    root_options: ?[]const u8 = null,
    esp_dev: ?[]const u8 = null,
    /// Where the new system mounts the ESP: /boot/efi, or /boot under systemd-boot.
    esp_at: []const u8 = "/boot/efi",

    /// Set when the root is encrypted: `root_dev` has to be opened first.
    luks: ?Luks = null,

    /// The root is the ZFS dataset `root_dev`: the pool has to be imported first.
    zfs: bool = false,
    /// The datasets to mount after the root one.
    datasets: []const Dataset = &.{},

    /// The other partitions mounted there, in mounting order (before the ESP).
    mounts: []const Extra = &.{},
    /// Partitions on other disks than the target that are formatted.
    other_formats: []const []const u8 = &.{},
    /// The Windows volumes this erases or formats; the screens ask about them separately.
    windows_lost: []const []const u8 = &.{},
    /// Windows volumes kept on a disk whose BIOS startup code is replaced; also asked about.
    boot_code_risk: []const []const u8 = &.{},
    /// The Windows volumes on any disk that stay: `windows.keep_advice` applies.
    windows_kept: []const []const u8 = &.{},

    /// Prints the plan as `--dry-run` and the summary screen show it.
    pub fn writeDryRun(self: Plan, w: *Io.Writer) Io.Writer.Error!void {
        for (self.steps, 1..) |s, n| {
            try w.print("# {d}. {s}\n", .{ n, s.desc });
            if (!s.when.isEmpty()) {
                try w.writeAll("   # runs only if");
                var first = true;
                const parts = [_]struct { l: []const []const u8, how: []const u8 }{
                    .{ .l = s.when.exists, .how = "all of these exist" },
                    .{ .l = s.when.any_of, .how = "one of these exists" },
                    .{ .l = s.when.none_of, .how = "none of these exists" },
                };
                for (parts) |part| {
                    if (part.l.len == 0) continue;
                    try w.print("{s} {s}:", .{ if (first) "" else "; and", part.how });
                    for (part.l) |pth| try w.print(" {s}", .{pth});
                    first = false;
                }
                try w.writeAll("; skipped otherwise\n");
            }
            if (s.soft) try w.writeAll("   # failure here is a warning, the install goes on\n");
            switch (s.action) {
                .command => |c| {
                    for (c.argv, 0..) |arg, i| {
                        if (i > 0) try w.writeByte(' ');
                        try writeQuoted(w, arg);
                    }
                    if (c.stdin) |in| {
                        if (c.secret_stdin) {
                            try w.writeAll("   # stdin: (hidden)\n");
                        } else {
                            try w.writeAll(" <<'EOF'\n");
                            try w.writeAll(in);
                            if (in.len == 0 or in[in.len - 1] != '\n') try w.writeByte('\n');
                            try w.writeAll("EOF\n");
                        }
                    } else try w.writeByte('\n');
                },
                .shell => try w.writeAll("open a shell in the new system (chroot " ++ target ++ ", interactive; skipped when unattended)\n"),
                .note => try w.writeAll("(nothing to run)\n"),
                .write_file => |f| {
                    try w.print("write {s} (mode {o:0>4})\n", .{ f.path, f.mode });
                    if (f.secret) {
                        try w.writeAll("    | (contents hidden)\n");
                        try w.writeByte('\n');
                        continue;
                    }
                    var lines = std.mem.splitScalar(u8, f.contents, '\n');
                    while (lines.next()) |l| {
                        if (l.len == 0 and lines.peek() == null) break;
                        try w.print("    | {s}\n", .{l});
                    }
                },
            }
            try w.writeByte('\n');
        }
    }
};

/// Writes `arg` shell-quoted, as the dry run and the log show it.
pub fn writeQuoted(w: *Io.Writer, arg: []const u8) !void {
    var plain = arg.len > 0;
    for (arg) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_@%+=:,./-", c) != null)) plain = false;
    }
    if (plain) return w.writeAll(arg);
    try w.writeByte('\'');
    for (arg) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

/// Either a plan, or the reason there isn't one.
pub const Result = union(enum) {
    plan: Plan,
    /// Why the installer refuses; shown to the user as is.
    refused: []const u8,
};

const Layout = struct {
    root_dev: []const u8,
    root_partuuid: []const u8,
    root_uuid: []const u8,
    esp_dev: ?[]const u8 = null,
    esp_uuid: ?[]const u8 = null,
    /// ESP will be (re)formatted, so it has no BOOTX64.EFI.
    esp_fresh: bool = false,
    /// Further partitions, parents first.
    extra: []const PlannedMount = &.{},
    /// An encrypted root: `root_dev` is the opened mapper, and the system boots only through its initramfs.
    luks: ?Luks = null,
    /// A ZFS root: `root_dev` is the root dataset. It too boots only through its initramfs.
    zfs: bool = false,
    /// A btrfs root in the subvolume `@` (the snapshot layout).
    subvolumes: bool = false,
};

pub const zfs_pool = "rpool";
pub const zfs_root = zfs_pool ++ "/ROOT/fenriros";
pub const zfs_home = zfs_pool ++ "/home";

/// What a rollback of the root leaves alone: its own btrfs subvolume or ZFS dataset.
const Separate = struct { at: []const u8, subvolume: []const u8, dataset: ?[]const u8 = null };
const separate = [_]Separate{
    .{ .at = "/.snapshots", .subvolume = "@snapshots" },
    .{ .at = "/home", .subvolume = "@home", .dataset = zfs_home },
    .{ .at = "/var/cache", .subvolume = "@cache", .dataset = zfs_pool ++ "/var/cache" },
    .{ .at = "/var/log", .subvolume = "@log", .dataset = zfs_pool ++ "/var/log" },
};

/// A ZFS dataset besides the root, and where it is mounted.
pub const Dataset = struct { name: []const u8, at: []const u8 };

/// Whether the install gets the layout for system snapshots and rollback (SPEC.md 5.3.7): with dklilo, on ZFS
/// wherever its pool is, or on the whole disk on btrfs when the live system can make subvolumes.
pub fn snapshotLayout(p: Probe, partitioning: answers_mod.Partitioning, loader: bl_mod.Bootloader, root_fs: fs_mod.Fs) bool {
    if (loader != .dklilo) return false;
    return root_fs == .zfs or (partitioning == .auto and root_fs == .btrfs and hasName(p.tools, "btrfs"));
}

/// Whether the installer has to make a /boot partition of its own: dklilo can't read the root, and the layout is
/// one the installer partitions. (With existing partitions the user chooses /boot.)
pub fn makesBoot(partitioning: answers_mod.Partitioning, loader: bl_mod.Bootloader, root_fs: fs_mod.Fs) bool {
    return partitioning != .existing and loader == .dklilo and !bl_mod.canReadRoot(loader, root_fs);
}

/// An encrypted root, with what it takes to open it again (the final screen's shell).
pub const Luks = struct {
    dev: []const u8,
    uuid: []const u8,
    name: []const u8,
    passphrase: []const u8,
};

const PlannedMount = struct {
    mount: Extra,
    fstab: files.FstabEntry,
    /// The options to try out before anything is copied (null: nothing was asked for).
    asked_options: ?[]const u8,
    format: ?[]const []const u8,
    /// The partition number on the target disk, or null on another disk.
    number: ?u32,
    /// A drive without partitions that is formatted: it gets a table and one partition first.
    new_table: ?[]const u8 = null,
    /// NTFS: only written to fstab. The install does not mount it (a hibernated Windows would stop it).
    fstab_only: bool = false,
    /// Swap space (also `fstab_only`): no directory, no mount, nothing copied or labelled there.
    swap: bool = false,
};

fn formatMount(b: *Builder, x: PlannedMount) !void {
    const argv = x.format orelse return;
    if (x.new_table) |drive| {
        try b.cmd(try b.fmt("Erase all signatures on {s}", .{drive}), &.{ "wipefs", "-a", drive });
        try b.cmdStdin(try b.fmt("Put one partition on {s}", .{drive}), &.{ "sfdisk", "--wipe-partitions", "always", drive }, try b.fmt("label: gpt\ntype={s}\n", .{files.guid_linux}), false);
        try waitForDevices(b);
    }
    if (x.swap) return b.cmd(try b.fmt("Make swap space on {s}", .{x.mount.dev}), argv);
    try b.cmd(try b.fmt("Format {s} for {s} ({s})", .{ x.mount.dev, x.mount.at, x.fstab.fstype }), argv);
}

/// The filesystem UUID for a partition that will be formatted: made from this run's random root
/// UUID and the device, so the plan stays pure.
fn extraUuid(arena: Allocator, ids: files.Ids, dev: []const u8) ![]u8 {
    var hash: [32]u8 = undefined;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(ids.root_fs_uuid);
    h.update(dev);
    h.final(&hash);
    return files.uuidFromBytes(arena, hash[0..16]);
}

/// Checks the extra mounts (SPEC.md 5.3.5) and says how each is made and mounted.
fn planMounts(b: *Builder, p: Probe, target_disk: Disk, a: Answers, ids: files.Ids, taken: []const ?[]const u8) BuildError![]const PlannedMount {
    const arena = b.arena;
    const sorted = try arena.dupe(mounts_mod.Mount, a.mounts);
    std.mem.sort(mounts_mod.Mount, sorted, {}, mounts_mod.before);
    var out: std.ArrayList(PlannedMount) = .empty;
    for (sorted) |m| {
        if (mounts_mod.atError(m.at)) |why| return b.refuse("mount point {s}: {s}", .{ m.at, why });
        const swap = mounts_mod.isSwap(m.at);
        // The live user's directory is removed with its contents, and `useradd` leaves a directory that is already
        // there as it is: without the skeleton files and, when the installer made it, owned by root.
        if (p.live_user.len > 0 and mounts_mod.within(m.at, try b.fmt("/home/{s}", .{p.live_user})))
            return b.refuse("{s} can't be a mount point: it is in the home directory of the live disc's user. Mount /home instead", .{m.at});
        if (a.user.len > 0 and mounts_mod.within(m.at, try b.fmt("/home/{s}", .{a.user})))
            return b.refuse("{s} can't be a mount point: it is in the home directory of the new user. Mount /home instead", .{m.at});
        for (a.extra_users) |u| {
            if (mounts_mod.within(m.at, try b.fmt("/home/{s}", .{u.name})))
                return b.refuse("{s} can't be a mount point: it is in the home directory of the new user {s}. Mount /home instead", .{ m.at, u.name });
        }
        var found: ?Partition = null;
        var on: Disk = undefined;
        for (p.disks) |d| if (d.findVolume(m.device)) |q| {
            found = q;
            on = d;
        };
        const q = found orelse return b.refuse("{s} (for {s}) is not a partition on any disk", .{ m.device, m.at });
        if (!std.mem.eql(u8, on.kind, "disk") or p.holdsLiveMedium(on)) return b.refuse("{s} (for {s}) is on the live medium or not on a disk", .{ q.path, m.at });
        if (q.mounted) return b.refuse("{s} (for {s}) is mounted or in use", .{ q.path, m.at });
        if (on.read_only) return b.refuse("{s} (for {s}) is on a read-only disk", .{ q.path, m.at });
        for (taken) |t| if (t) |used| if (std.mem.eql(u8, used, q.path)) return b.refuse("{s} (for {s}) is already the root, the ESP or the BIOS boot partition", .{ q.path, m.at });
        for (out.items) |o| {
            if (std.mem.eql(u8, o.mount.dev, q.path) or (o.new_table != null and std.mem.eql(u8, o.new_table.?, q.path))) return b.refuse("{s} is given two mount points", .{q.path});
            if (!swap and std.mem.eql(u8, o.mount.at, m.at)) return b.refuse("two partitions are mounted at {s}", .{m.at});
        }
        const same_disk = std.mem.eql(u8, on.path, target_disk.path);
        const whole = q.number == 0;
        if (whole and same_disk) return b.refuse("{s} (for {s}) is the disk being installed to", .{ q.path, m.at });
        if (whole and swap) return b.refuse("{s} is a drive without partitions: make a partition on it for swap first", .{q.path});
        const boot = std.mem.eql(u8, m.at, "/boot");
        if (boot) {
            if (a.bootloader == .@"systemd-boot") return b.refuse("with systemd-boot, /boot is the EFI System Partition: no other partition can be mounted there", .{});
            if (!same_disk) return b.refuse("/boot must be on the disk being installed to ({s}), where the boot loader looks", .{target_disk.path});
            if (q.size < 256 * MiB) return b.refuse("/boot partition {s} is smaller than 256 MiB", .{q.path});
        }
        const options = m.options;
        if (options) |o| {
            if (mounts_mod.optionsError(o)) |why| return b.refuse("options for {s}: {s}", .{ m.at, why });
            if (std.mem.eql(u8, m.at, "/var") or boot) if (mounts_mod.hasOption(o, "noauto") or mounts_mod.hasOption(o, "ro")) return b.refuse("{s} can't be mounted with noauto or ro: the system needs to use it", .{m.at});
        }
        var entry: files.FstabEntry = undefined;
        var format: ?[]const []const u8 = null;
        var dev = q.path;
        var ntfs = false;
        if (swap) {
            if (isEspType(q.parttype) or isBiosBootType(q.parttype)) return b.refuse("{s} is an EFI System or BIOS boot partition; it can't be swap", .{q.path});
            var uuid: []const u8 = undefined;
            if (m.format) {
                uuid = try extraUuid(arena, ids, dev);
                format = try arena.dupe([]const u8, &.{ "mkswap", "-L", "swap", "-U", uuid, dev });
            } else {
                // Kept: it must already be swap space (cfdisk's "Linux swap" type alone writes no signature).
                if (!std.mem.eql(u8, q.fstype orelse "", "swap")) return b.refuse("{s} holds {s}, not swap space: format it to use it as swap (mkswap)", .{ q.path, q.fstype orelse "nothing" });
                uuid = q.uuid orelse return b.refuse("{s} (for swap) has no UUID", .{q.path});
            }
            entry = .{ .uuid = uuid, .at = "none", .fstype = "swap", .options = options orelse "defaults", .pass = 0 };
        } else if (m.format) {
            if (whole) dev = try files.partitionPath(arena, on.name, 1);
            if (isEspType(q.parttype) or isBiosBootType(q.parttype)) return b.refuse("{s} is an EFI System or BIOS boot partition; it is not formatted for {s}", .{ q.path, m.at });
            const check: fs_mod.BootCheck = .{ .readable = !boot or bl_mod.canReadRoot(a.bootloader, m.fs), .loader = bl_mod.info(a.bootloader).name };
            switch (try fs_mod.availability(arena, m.fs, p.tools, p.kernel_builtin, check)) {
                .ok => {},
                .unusable => |why| return b.refuse("{s} can't be used for {s}: {s}", .{ fs_mod.info(m.fs).name, m.at, why }),
            }
            const fi = fs_mod.info(m.fs);
            const uuid = try extraUuid(arena, ids, dev);
            format = try fs_mod.mkfsArgv(arena, m.fs, if (boot) "dkboot" else "dkdata", uuid, dev, true, boot and a.bootloader == .grub);
            entry = .{ .uuid = uuid, .at = m.at, .fstype = fi.fstab_type, .options = options orelse mounts_mod.defaultOptions(m.at, fi.fstab_type), .pass = if (fi.fsck_pass == 0) 0 else 2 };
        } else {
            if (!mounts_mod.mayKeep(m.at)) return b.refuse("{s} must be formatted: the install puts the new system's files there", .{m.at});
            const fstype = q.fstype orelse return b.refuse("{s} (for {s}) has no filesystem: format it", .{ q.path, m.at });
            if (!mounts_mod.keepableFs(fstype)) return b.refuse("{s} (for {s}) holds {s}, which can't be mounted by the installer", .{ q.path, m.at, fstype });
            const fat = std.mem.eql(u8, fstype, "vfat");
            if (fat and std.mem.eql(u8, m.at, "/home")) return b.refuse("/home can't be on FAT, which has no file owners", .{});
            const uuid = q.uuid orelse return b.refuse("{s} (for {s}) has no filesystem UUID", .{ q.path, m.at });
            const ext = std.mem.startsWith(u8, fstype, "ext");
            ntfs = mounts_mod.isNtfs(fstype);
            if (ntfs) {
                if (mounts_mod.systemMount(m.at)) return b.refuse("{s} can't be on NTFS, which has no Linux file owners", .{m.at});
                if (options) |o| if (!mounts_mod.hasOption(o, "nofail")) return b.refuse("the options for {s} (NTFS) need nofail: Windows can leave the drive in a state that Linux won't mount", .{m.at});
            }
            entry = .{ .uuid = uuid, .at = m.at, .fstype = if (ntfs) "ntfs3" else fstype, .options = options orelse mounts_mod.defaultOptions(m.at, fstype), .pass = if (ext or fat) 2 else 0 };
        }
        try out.append(arena, .{
            .mount = .{ .dev = dev, .at = m.at, .fat = std.mem.eql(u8, entry.fstype, "vfat"), .kept = !m.format, .options = options },
            .fstab = entry,
            .asked_options = options,
            .format = format,
            .number = if (same_disk) q.number else null,
            .new_table = if (whole and m.format) q.path else null,
            .fstab_only = ntfs or swap,
            .swap = swap,
        });
    }
    return out.items;
}

/// Looks at a /home that is going to be kept, mounted read-only with its options. It may not hold a directory named
/// like the live user (that user is removed, directory and all), nor, when an ssh key is to be set up, a .ssh
/// directory of the new user (its keys would be written over).
fn checkKeptHome(b: *Builder, p: Probe, a: Answers, x: PlannedMount) !void {
    const ssh_keys = if (a.ssh) |s| s.authorized_keys.len > 0 or s.generate_key else false;
    const live: []const u8 = p.live_user;
    const dot_ssh: []const u8 = if (ssh_keys) try b.fmt("{s}/.ssh", .{a.user}) else "";
    if (live.len == 0 and dot_ssh.len == 0) return;
    var what: std.ArrayList(u8) = .empty;
    if (live.len > 0) try what.appendSlice(b.arena, try b.fmt("no directory \"{s}\"", .{live}));
    if (dot_ssh.len > 0) try what.appendSlice(b.arena, try b.fmt("{s}no {s} (an ssh key is to be set up there)", .{ if (live.len > 0) " and " else "", dot_ssh }));
    try b.cmd(try b.fmt("Check the kept /home before anything is changed: it must have {s}", .{what.items}), &.{
        "sh",        "-c",
        \\d=/run/dkrescue-install/optcheck
        \\mkdir -p "$d" && mount -o "$1" "$2" "$d" || exit 1
        \\r=0
        \\for name in "$3" "$4"; do
        \\    if [ -n "$name" ] && { [ -e "$d/$name" ] || [ -L "$d/$name" ]; }; then
        \\        echo "the kept /home already has $name: nothing has been changed" >&2
        \\        r=1
        \\    fi
        \\done
        \\umount "$d"
        \\exit $r
        ,
        "sh",        if (x.asked_options) |o| try b.fmt("{s},ro", .{o}) else "ro",
        x.mount.dev, live,
        dot_ssh,
    });
}

/// Looks at a root that is going to be kept, mounted read-only: what the install deletes or
/// writes over under /home must not be there. (With a separate /home, that one is what is used.)
fn checkKeptRoot(b: *Builder, p: Probe, a: Answers, dev: []const u8) !void {
    for (a.mounts) |m| if (std.mem.eql(u8, m.at, "/home")) return;
    const ssh_keys = if (a.ssh) |s| s.authorized_keys.len > 0 or s.generate_key else false;
    const live: []const u8 = if (p.live_user.len > 0) try b.fmt("home/{s}", .{p.live_user}) else "";
    const dot_ssh: []const u8 = if (ssh_keys) try b.fmt("home/{s}/.ssh", .{a.user}) else "";
    if (live.len == 0 and dot_ssh.len == 0) return;
    var what: std.ArrayList(u8) = .empty;
    if (live.len > 0) try what.appendSlice(b.arena, try b.fmt("no /{s}", .{live}));
    if (dot_ssh.len > 0) try what.appendSlice(b.arena, try b.fmt("{s}no /{s} (an ssh key is to be set up there)", .{ if (live.len > 0) " and " else "", dot_ssh }));
    try b.cmd(try b.fmt("Check the kept root before anything is changed: it must have {s}", .{what.items}), &.{
        "sh",    "-c",
        \\d=/run/dkrescue-install/optcheck
        \\mkdir -p "$d" && mount -o "$1" "$2" "$d" || exit 1
        \\r=0
        \\for name in "$3" "$4"; do
        \\    if [ -n "$name" ] && { [ -e "$d/$name" ] || [ -L "$d/$name" ]; }; then
        \\        echo "the kept root already has /$name: nothing has been changed" >&2
        \\        r=1
        \\    fi
        \\done
        \\umount "$d"
        \\exit $r
        ,
        "sh",    if (a.root_options) |o| try b.fmt("{s},ro", .{o}) else "ro",
        dev,     live,
        dot_ssh,
    });
}

/// `mount`, with the asked-for options if there are any.
fn mountCmd(b: *Builder, desc: []const u8, dev: []const u8, at: []const u8, options: ?[]const u8) !void {
    if (options) |o| return b.cmd(desc, &.{ "mount", "-o", try b.fmt("{s}" ++ install_mount_flags, .{o}), dev, at });
    try b.cmd(desc, &.{ "mount", dev, at });
}

/// Mounts `dev` once with the options fstab will give it. A line `mount -a` rejects stops the
/// new system's boot, so a mistake has to show now.
fn tryOptions(b: *Builder, dev: []const u8, at: []const u8, options: []const u8) !void {
    const dir = "/run/dkrescue-install/optcheck";
    try b.cmd("Create a directory to try mount options on", &.{ "mkdir", "-p", dir });
    try b.cmd(try b.fmt("Try the mount options for {s}", .{at}), &.{ "mount", "-o", options, dev, dir });
    try b.cmd("Unmount it again", &.{ "umount", dir });
}

const Builder = struct {
    arena: Allocator,
    steps: std.ArrayList(Step) = .empty,
    refusal: ?[]const u8 = null,
    root_dev: []const u8 = "",
    esp_dev: ?[]const u8 = null,
    esp_at: []const u8 = "/boot/efi",
    mounts: []const Extra = &.{},
    boot_code_risk: []const []const u8 = &.{},
    windows_lost: []const []const u8 = &.{},
    datasets: []const Dataset = &.{},
    other_formats: []const []const u8 = &.{},
    root_options: ?[]const u8 = null,
    luks: ?Luks = null,
    zfs: bool = false,

    fn refuse(self: *Builder, comptime f: []const u8, args: anytype) error{Refused} {
        self.refusal = std.fmt.allocPrint(self.arena, f, args) catch "out of memory";
        return error.Refused;
    }

    fn softenLast(self: *Builder) void {
        self.steps.items[self.steps.items.len - 1].soft = true;
    }

    fn cmd(self: *Builder, desc: []const u8, argv: []const []const u8) !void {
        try self.steps.append(self.arena, .{
            .desc = desc,
            .action = .{ .command = .{ .argv = try self.arena.dupe([]const u8, argv) } },
        });
    }

    fn cmdStdin(self: *Builder, desc: []const u8, argv: []const []const u8, stdin: []const u8, secret: bool) !void {
        try self.steps.append(self.arena, .{
            .desc = desc,
            .action = .{ .command = .{
                .argv = try self.arena.dupe([]const u8, argv),
                .stdin = stdin,
                .secret_stdin = secret,
            } },
        });
    }

    fn file(self: *Builder, desc: []const u8, path: []const u8, contents: []const u8, mode: u32) !void {
        try self.steps.append(self.arena, .{
            .desc = desc,
            .action = .{ .write_file = .{ .path = path, .contents = contents, .mode = mode } },
        });
    }

    fn fileWhen(self: *Builder, desc: []const u8, path: []const u8, contents: []const u8, mode: u32, when: Condition) !void {
        try self.steps.append(self.arena, .{
            .desc = desc,
            .action = .{ .write_file = .{ .path = path, .contents = contents, .mode = mode } },
            .when = when,
        });
    }

    fn fmt(self: *Builder, comptime f: []const u8, args: anytype) ![]u8 {
        return std.fmt.allocPrint(self.arena, f, args);
    }
};

fn hasName(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn pwText(pw: answers_mod.Password) []const u8 {
    return switch (pw) {
        .hash, .plain => |t| t,
    };
}

/// Hashes need `chpasswd -e`; typed passwords don't.
fn chpasswdArgv(pw: answers_mod.Password) []const []const u8 {
    return switch (pw) {
        .hash => &.{ "chpasswd", "-R", target, "-e" },
        .plain => &.{ "chpasswd", "-R", target },
    };
}

fn isEspType(t: ?[]const u8) bool {
    const s = t orelse return false;
    return std.ascii.eqlIgnoreCase(s, files.guid_esp) or std.ascii.eqlIgnoreCase(s, "0xef");
}

fn isBiosBootType(t: ?[]const u8) bool {
    const s = t orelse return false;
    return std.ascii.eqlIgnoreCase(s, files.guid_bios_boot);
}

/// Whether `useradd` would fail because the system already has `name`. The live user's name
/// is free: that account is removed first.
pub fn userTaken(p: Probe, name: []const u8) bool {
    if (std.mem.eql(u8, name, "root")) return true;
    if (std.mem.eql(u8, name, p.live_user)) return false;
    for (p.accounts) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What to do about a partition for which `ntfsCutShort` is true.
pub fn ntfsCutShortText(arena: Allocator, q: Partition) Allocator.Error![]const u8 {
    const need = q.ntfs_bytes.? + 512;
    return std.fmt.allocPrint(arena, "{s} is {d} MiB, but the NTFS filesystem on it is {d} MiB: the partition was made smaller and the filesystem was not. Nothing should be written after it. In cfdisk, resize {s} back to at least {d} sectors of 512 bytes (delete any new partition after it first). Then shrink it from Windows (Disk Management, Shrink Volume)", .{ q.path, q.size / MiB, need / MiB, q.path, need / 512 });
}

/// Builds the plan for `answers` on the machine described by `p`.
/// `ids` supplies the UUIDs for filesystems and partitions that don't exist yet.
pub fn build(arena: Allocator, p: Probe, a: Answers, ids: files.Ids) Allocator.Error!Result {
    var b: Builder = .{ .arena = arena };
    var machine = p;
    if (a.firmware == .bios) machine.firmware = .bios;
    if (buildSteps(&b, machine, a, ids)) |_| {
        return .{ .plan = .{
            .partitioning = a.partitioning,
            .steps = b.steps.items,
            .programs = try collectPrograms(arena, b.steps.items),
            .root_dev = b.root_dev,
            .esp_dev = b.esp_dev,
            .esp_at = b.esp_at,
            .mounts = b.mounts,
            .root_options = b.root_options,
            .luks = b.luks,
            .zfs = b.zfs,
            .datasets = b.datasets,
            .other_formats = b.other_formats,
            .windows_lost = b.windows_lost,
            .boot_code_risk = b.boot_code_risk,
            .windows_kept = try windows.kept(arena, p, b.windows_lost),
        } };
    } else |err| switch (err) {
        error.Refused => return .{ .refused = b.refusal.? },
        error.OutOfMemory => return error.OutOfMemory,
    }
}

fn collectPrograms(arena: Allocator, steps: []const Step) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (steps) |s| {
        // A conditional step names its own program in its condition.
        if (!s.when.isEmpty()) continue;
        const c = switch (s.action) {
            .command => |c| c,
            else => continue,
        };
        const prog = std.fs.path.basename(c.argv[0]);
        var seen = false;
        for (list.items) |q| if (std.mem.eql(u8, q, prog)) {
            seen = true;
        };
        if (!seen) try list.append(arena, prog);
    }
    return list.items;
}

const BuildError = error{ Refused, OutOfMemory };

fn buildSteps(b: *Builder, p: Probe, answers: Answers, ids: files.Ids) BuildError!void {
    const arena = b.arena;
    var a = answers;
    if (!p.is_live) return b.refuse("not running from the live disc", .{});
    var disk = p.findDisk(a.disk) orelse return b.refuse("disk {s} not found", .{a.disk});
    if (probe_mod.ineligible(p, disk, a.partitioning == .auto)) |why| {
        return b.refuse("{s} can't be used: {s}", .{ disk.path, why.text() });
    }
    if (userTaken(p, a.user)) return b.refuse("the user name {s} is already taken by an account or group in the system", .{a.user});
    for (a.extra_users, 0..) |u, i| {
        if (userTaken(p, u.name)) return b.refuse("the user name {s} is already taken by an account or group in the system", .{u.name});
        if (std.mem.eql(u8, u.name, a.user)) return b.refuse("the user name {s} is used twice", .{u.name});
        for (a.extra_users[0..i]) |o| if (std.mem.eql(u8, o.name, u.name)) return b.refuse("the user name {s} is used twice", .{u.name});
    }
    // A shrunk NTFS partition whose filesystem was not shrunk: what is past its end can still be saved only while
    // nothing has been written there. Not for a disk or partition that is erased anyway.
    if (a.partitioning != .auto) for (disk.partitions) |q| {
        if (!q.ntfsCutShort()) continue;
        var erased = a.partitioning == .existing and a.format_root and a.root != null and
            (std.mem.eql(u8, q.name, a.root.?) or std.mem.eql(u8, q.path, a.root.?));
        for (a.mounts) |m| if (m.format and (std.mem.eql(u8, m.device, q.name) or std.mem.eql(u8, m.device, q.path))) {
            erased = true;
        };
        if (!erased) return b.refuse("{s}", .{try ntfsCutShortText(arena, q)});
    };
    // Windows made smaller first: from here on `disk` is the disk as it will be.
    var shrunk: ?shrink_mod.Shrunk = null;
    if (a.shrink) |name| {
        if (a.partitioning != .@"free-space") return b.refuse("shrinking Windows goes with installing into unused space", .{});
        shrunk = switch (try shrink_mod.shrink(arena, p, disk, name, a.shrink_gib)) {
            .ok => |s| s,
            .refused => |why| return b.refuse("{s}", .{why}),
        };
        disk = shrunk.?.disk;
    }
    // Before anything else is planned: Windows is only destroyed when that was asked for by name.
    b.windows_lost = try windows.atRisk(arena, p, a);
    if (b.windows_lost.len > 0 and !a.erase_windows)
        return b.refuse("this would destroy Windows or its data: {s}. Choose other partitions or another disk, or, to destroy it, set [install] erase_windows = true", .{try std.mem.join(arena, ", ", b.windows_lost)});
    b.boot_code_risk = try windows.bootCodeAtRisk(arena, p, a);
    if (b.boot_code_risk.len > 0 and !a.replace_windows_boot_code)
        return b.refuse("a BIOS boot loader on {s} replaces its startup code, and Windows or NTFS data stays on that disk: {s}. Windows may then not start. To do it anyway, set [install] replace_windows_boot_code = true", .{ disk.path, try std.mem.join(arena, ", ", b.boot_code_risk) });
    const newest = p.kernel orelse return b.refuse("no vmlinuz-* kernel found in the system image", .{});

    // The root filesystem (SPEC.md 5.3.4): its tools are on the live disc and the
    // installed kernel can mount it; otherwise say why, before anything is written.
    const loader = a.bootloader;
    const keep_root = a.partitioning == .existing and !a.format_root;
    if (keep_root) {
        const root = disk.findPartition(a.root.?) orelse return b.refuse("root partition {s} is not on {s}", .{ a.root.?, disk.path });
        a.root_fs = fs_mod.keptRoot(root.fstype) orelse
            return b.refuse("root partition {s} holds {s}, which can't be kept as a root (ext2, ext3, ext4, btrfs or xfs can); it has to be formatted", .{ root.path, root.fstype orelse "no filesystem" });
        if (loader == .@"systemd-boot")
            return b.refuse("a kept root can't be used with systemd-boot, which moves everything in /boot to the EFI System Partition: choose dklilo or GRUB, or format the root", .{});
    }
    // The kernel the new system boots. An image can carry two (FenrirOS's ZFS images: linux, the newest, and
    // linux-zfs, on the newest series OpenZFS supports): a system that uses ZFS gets the newest one ZFS's module is
    // built for, any other the newest one it is not built for. The other one is removed below. With manifests the
    // choice goes by release (`newestKernel`); `newest`, from the image's file names, is for images without them.
    const zfs_kernel: ?probe_mod.Kernel = if (usesZfs(p, a, disk)) probe_mod.newestKernel(p.kernels, true) else null;
    const kernel = if (zfs_kernel) |k| k.image else if (probe_mod.newestKernel(p.kernels, false)) |k| k.image else newest;
    const release: ?[]const u8 = if (probe_mod.kernelByImage(p.kernels, kernel)) |k| k.release else null;
    if (zfsKernelWithoutZfs(p.kernels, kernel, zfs_kernel != null)) |other|
        return b.refuse("the kernel chosen, {s}, is the one built for ZFS, which this system does not use and which is removed from it (with its modules: it would not boot); the image has {s} for it", .{ kernel, other });
    const fw: bl_mod.Firmware = if (p.firmware == .uefi) .uefi else .bios;
    switch (try bl_mod.availability(arena, loader, fw, p.tools, p.paths)) {
        .ok => {},
        .unusable => |why| return b.refuse("the boot loader {s} can't be used: {s}", .{ bl_mod.info(loader).name, why }),
    }
    var own_boot = false;
    if (a.partitioning == .existing) for (a.mounts) |m| if (std.mem.eql(u8, m.at, "/boot")) {
        own_boot = true;
    };
    const boot_check: fs_mod.BootCheck = .{
        .readable = bl_mod.canReadRoot(loader, a.root_fs) or own_boot or makesBoot(a.partitioning, loader, a.root_fs),
        .loader = bl_mod.info(loader).name,
        .zfs = p.zfs and loader == .dklilo,
        .initramfs = p.initramfs,
    };
    // A kept root needs no mkfs.
    const tools = if (keep_root) fs_mod.info(a.root_fs).tools else p.tools;
    switch (try fs_mod.availability(arena, a.root_fs, tools, p.kernel_builtin, boot_check)) {
        .ok => {},
        .unusable => |why| return b.refuse("the root filesystem {s} can't be used: {s}", .{ fs_mod.info(a.root_fs).name, why }),
    }

    if (a.encrypt_public_key != null and (a.encrypt_passphrase == null or a.encrypted_passphrase == null))
        return b.refuse("the passphrase for encrypt_public_key could not be made (is age on the live system, and is the key one it takes?)", .{});
    if (a.encrypt_passphrase) |pw| {
        if (a.partitioning != .auto) return b.refuse("encryption works only when the whole disk is used, so far", .{});
        if (loader != .dklilo) return b.refuse("encryption works only with dklilo, so far", .{});
        if (!p.luks) return b.refuse("this image can't boot an encrypted root: it needs cryptsetup, cryptsetup-initramfs and dkinitramfs", .{});
        if (answers_mod.passphraseError(pw)) |why| return b.refuse("the passphrase: {s}", .{why});
        if (a.root_fs == .zfs) return b.refuse("encryption is not offered with ZFS yet", .{});
    }
    const snapshots = snapshotLayout(p, a.partitioning, loader, a.root_fs);
    if (a.partitioning == .auto and (a.encrypt_passphrase != null or makesBoot(a.partitioning, loader, a.root_fs) or snapshots)) {
        if (p.rootfs_size) |rs| if (disk.size < probe_mod.minDiskSize(rs) + 2048 * MiB) return b.refuse("{s} is too small: this layout needs 2 GiB more for a separate /boot", .{disk.path});
    }
    if (snapshots) for (a.mounts) |m| if (mounts_mod.within(m.at, "/.snapshots"))
        return b.refuse("{s} can't be a mount point: /.snapshots is where the system's snapshots go", .{m.at});
    // The pool's other datasets (/home) are mounted by this service.
    const zfs_service: ?probe_mod.Service = if (a.root_fs != .zfs) null else probe_mod.findService(p.services, "zfs") orelse
        return b.refuse("a ZFS root needs the image's zfs service, which it does not have", .{});
    if (a.root_fs == .zfs and hasName(a.services_disable, "zfs")) return b.refuse("a ZFS root needs the zfs service, which is in the services to disable", .{});
    if (a.root_fs == .zfs and a.root_options != null) return b.refuse("mount options for / can't be set with ZFS, whose root has no fstab line", .{});
    // The pool is imported by name at boot, which fails when two have it.
    if (a.root_fs == .zfs) for (p.disks) |d| {
        if (a.partitioning == .auto and std.mem.eql(u8, d.path, disk.path)) continue;
        var volumes: std.ArrayList(Partition) = .empty;
        try volumes.appendSlice(arena, d.partitions);
        if (d.whole()) |w| try volumes.append(arena, w);
        for (volumes.items) |q| {
            if (!std.mem.eql(u8, q.fstype orelse "", "zfs_member") or !std.mem.eql(u8, q.label orelse "", zfs_pool)) continue;
            var replaced = a.partitioning == .existing and std.mem.eql(u8, d.path, disk.path) and
                (std.mem.eql(u8, q.name, a.root.?) or std.mem.eql(u8, q.path, a.root.?));
            for (a.mounts) |m| if (m.format and (std.mem.eql(u8, m.device, q.name) or std.mem.eql(u8, m.device, q.path))) {
                replaced = true;
            };
            if (!replaced) return b.refuse("{s} holds a ZFS pool named {s}, the name of the new system's pool, and with two of them it would not boot. Rename or remove that one", .{ q.path, zfs_pool });
        }
    };
    if (a.text_login_entry) {
        if (loader != .dklilo) return b.refuse("the text login boot entry is made only with dklilo", .{});
        if (!p.text_boot) return b.refuse("this image has no text-boot service (dinit-services r23 or later), so the text login entry would still start the desktop", .{});
    }

    // First of all: nothing is erased unless the way to get the passphrase back could be written.
    if (a.encrypt_key_output) |path| if (a.encrypted_passphrase) |blob| {
        try b.cmd("Create the folder for the encrypted passphrase", &.{ "mkdir", "-p", std.fs.path.dirname(path) orelse "/" });
        try b.file("Save the encrypted passphrase", path, blob, 0o600);
    };

    // Other drives beside a layout the installer makes itself (existing partitions plan theirs below).
    var drives: []const PlannedMount = &.{};
    if (a.partitioning != .existing and a.mounts.len > 0) {
        for (a.mounts) |m| {
            if (std.mem.eql(u8, m.at, "/boot")) return b.refuse("/boot can be put on a chosen partition only with existing partitions", .{});
            // A layout the installer makes has no swap partition (SPEC.md 5.3.1): the new system uses zram.
            if (mounts_mod.isSwap(m.at)) return b.refuse("{s}: swap can be set up only with existing partitions", .{m.device});
            const q = disk.findVolume(m.device) orelse if (std.mem.eql(u8, m.device, disk.path) or std.mem.eql(u8, m.device, disk.name))
                return b.refuse("{s} (for {s}) is the disk being installed to", .{ m.device, m.at })
            else
                continue;
            if (a.partitioning == .auto) return b.refuse("{s} (for {s}) is on {s}, which gets erased", .{ q.path, m.at, disk.path });
            if (m.format or isEspType(q.parttype)) return b.refuse("{s} (for {s}): a free-space install changes nothing that is on {s}", .{ q.path, m.at, disk.path });
        }
        drives = try planMounts(b, p, disk, a, ids, &.{});
        // While nothing has been changed yet.
        for (drives) |x| if (x.mount.kept and std.mem.eql(u8, x.mount.at, "/home")) try checkKeptHome(b, p, a, x);
    }
    // A ZFS dataset is made unless a drive is mounted there (or above it). Nothing can be mounted inside one: the
    // datasets are mounted by their own service, in no order with fstab.
    var datasets: std.ArrayList(Dataset) = .empty;
    if (a.root_fs == .zfs) for (separate) |sep_part| {
        const name = sep_part.dataset orelse continue;
        var covered = false;
        for (a.mounts) |m| if (mounts_mod.within(sep_part.at, m.at)) {
            covered = true;
        };
        if (covered) continue;
        for (a.mounts) |m| if (mounts_mod.within(m.at, sep_part.at))
            return b.refuse("{s} can't be a mount point: with ZFS, {s} is a dataset that would cover it. Mount a drive at {s} or elsewhere", .{ m.at, sep_part.at, sep_part.at });
        try datasets.append(arena, .{ .name = name, .at = sep_part.at });
    };
    b.datasets = datasets.items;

    var layout: Layout = switch (a.partitioning) {
        .auto => blk: {
            const esp_mib = autoEsp(p, a, disk);
            break :blk if (a.root_fs == .zfs) try planAutoZfs(b, disk, ids, esp_mib) else if (a.encrypt_passphrase) |pw| try planAutoEncrypted(b, disk, a.root_fs, ids, pw, esp_mib) else if (snapshots or makesBoot(.auto, loader, a.root_fs)) try planAutoBoot(b, disk, a.root_fs, ids, esp_mib) else try planAuto(b, disk, a.root_fs, a.bootloader == .grub, ids, esp_mib);
        },
        .@"free-space" => try planFreeSpace(b, p, disk, a, shrunk, ids),
        .existing => try planExisting(b, p, disk, a, ids),
    };
    if (drives.len > 0) {
        for (drives) |x| try formatMount(b, x);
        layout.extra = try std.mem.concat(arena, PlannedMount, &.{ layout.extra, drives });
    }
    const subvolumes = snapshots and a.root_fs == .btrfs;
    if (subvolumes) {
        layout.extra = try planSubvolumes(b, layout, a.mounts);
        layout.subvolumes = true;
    }
    // The root's options: as typed (existing partitions), or the subvolume of the snapshot layout.
    const root_options: ?[]const u8 = if (subvolumes) "subvol=@" else a.root_options;

    b.root_dev = layout.root_dev;
    b.luks = layout.luks;
    b.zfs = layout.zfs;
    b.esp_dev = layout.esp_dev;
    if (a.root_options) |o| {
        if (mounts_mod.optionsError(o)) |why| return b.refuse("options for /: {s}", .{why});
        // With no initramfs the kernel needs rootflags= for a subvolume, and a kernel path to
        // match. Only update-grub writes those; a newly formatted root has no subvolume at all.
        var opts = std.mem.splitScalar(u8, o, ',');
        while (opts.next()) |x| if (std.mem.startsWith(u8, x, "subvol=") or std.mem.startsWith(u8, x, "subvolid=")) {
            if (a.format_root or loader != .grub) return b.refuse("{s} for / works only with a kept btrfs root and GRUB: otherwise the new system would not boot", .{x});
        };
        if (mounts_mod.hasOption(o, "ro") or mounts_mod.hasOption(o, "noauto")) return b.refuse("/ can't be mounted with ro or noauto", .{});
        try tryOptions(b, layout.root_dev, "/", o);
    }
    for (layout.extra) |x| if (x.asked_options) |o| if (!x.fstab_only) try tryOptions(b, x.mount.dev, x.mount.at, o);

    // 2. Mount
    try b.cmd("Create the mount point", &.{ "mkdir", "-p", target });
    if (layout.zfs) {
        try b.cmd("Mount the root dataset", &.{ "zfs", "mount", zfs_root });
        var var_made = false;
        for (b.datasets) |ds| {
            if (std.mem.eql(u8, ds.name, zfs_home)) {
                try b.cmd("Create the /home dataset", &.{ "zfs", "create", "-o", "mountpoint=/home", zfs_home });
                continue;
            }
            // Only a parent: /var itself belongs to the root, and is rolled back with it.
            if (!var_made) try b.cmd("Create the parent of the /var datasets", &.{ "zfs", "create", "-o", "canmount=off", "-o", "mountpoint=/var", zfs_pool ++ "/var" });
            var_made = true;
            try b.cmd(try b.fmt("Create the {s} dataset", .{ds.at}), &.{ "zfs", "create", try arena.dupe(u8, ds.name) });
        }
    } else try mountCmd(b, "Mount the root filesystem", layout.root_dev, target, root_options);
    b.root_options = root_options;
    // systemd-boot reads only the ESP, so the kernels live on it: it is /boot. The others
    // keep /boot on the root and mount the ESP at /boot/efi.
    const esp_at: []const u8 = if (loader == .@"systemd-boot") "/boot" else "/boot/efi";
    b.esp_at = esp_at;
    const esp_mnt: []const u8 = if (loader == .@"systemd-boot") target ++ "/boot" else target ++ "/boot/efi";
    var extra: std.ArrayList(Extra) = .empty;
    var other_formats: std.ArrayList([]const u8) = .empty;
    // The image's `filesystems` service, which mounts /etc/fstab at boot, logs to /var/log: without that directory on
    // the root itself it never starts and nothing gets mounted. Its log is moved to /run below; this stays in case
    // an image words that line differently.
    for (layout.extra) |x| if (std.mem.eql(u8, x.mount.at, "/var"))
        try b.cmd("Create /var/log on the root, under the separate /var", &.{ "mkdir", "-p", target ++ "/var/log" });
    for (layout.extra) |x| {
        // The drive itself, when all of it is taken: that is the name to confirm.
        if (x.format != null and x.number == null) try other_formats.append(arena, x.new_table orelse x.mount.dev);
        // Swap has no directory and is never mounted; the new system turns it on from fstab.
        if (x.swap) continue;
        const at = try b.fmt("{s}{s}", .{ target, x.mount.at });
        try b.cmd(try b.fmt("Create {s}", .{x.mount.at}), &.{ "mkdir", "-p", at });
        if (x.fstab_only) continue;
        try mountCmd(b, try b.fmt("Mount {s}", .{x.mount.at}), x.mount.dev, at, x.mount.options);
        try extra.append(arena, x.mount);
    }
    b.mounts = extra.items;
    b.other_formats = other_formats.items;
    if (layout.esp_dev) |esp| if (loader != .@"systemd-boot") {
        try b.cmd("Create /boot/efi", &.{ "mkdir", "-p", target ++ "/boot/efi" });
        try b.cmd("Mount the EFI System Partition", &.{ "mount", esp, target ++ "/boot/efi" });
    };

    // 3. Copy the system
    // Kept partitions are left out: `unsquashfs` would give their top directory the image's owner and permissions and
    // write over files of the same name.
    var copy: std.ArrayList([]const u8) = .empty;
    try copy.appendSlice(arena, &.{ "unsquashfs", "-percentage", "-f", "-d", target });
    var left_out: std.ArrayList([]const u8) = .empty;
    for (b.mounts) |m| if (m.kept) try left_out.append(arena, m.at[1..]);
    if (left_out.items.len > 0) try copy.append(arena, "-excludes");
    try copy.append(arena, rootfs_sfs);
    try copy.appendSlice(arena, left_out.items);
    try b.cmd("Copy the system from the disc image", copy.items);
    if (loader == .@"systemd-boot") {
        // /boot came in on the root; move what is there onto the ESP, which then covers it. (A copy
        // straight to FAT would fail to set owners and modes, so the files are copied without them.)
        const esp = layout.esp_dev orelse return b.refuse("systemd-boot needs an EFI System Partition", .{});
        try b.cmd("Keep the kernel files aside", &.{ "sh", "-c", "mkdir -p " ++ boot_stash ++ " && cp -a " ++ target ++ "/boot/. " ++ boot_stash ++ "/ && rm -rf " ++ target ++ "/boot/*" });
        try b.cmd("Mount the EFI System Partition as /boot", &.{ "mount", "-o", "umask=0077", esp, target ++ "/boot" });
        try b.cmd("Put the kernel files on the EFI System Partition", &.{ "sh", "-c", "cp -r --no-preserve=all " ++ boot_stash ++ "/. " ++ target ++ "/boot/ && rm -rf " ++ boot_stash });
    }

    if (a.encrypted_passphrase) |blob| try b.file("Keep the encrypted passphrase on /boot", target ++ "/boot/disk-passphrase.age", blob, 0o600);

    // The initramfs takes this copy, and the pool is imported under it at boot.
    if (layout.zfs) try b.cmd("Make the new system's host id", &.{ "zgenhostid", "-f", "-o", target ++ "/etc/hostid" });

    // 4. fstab
    var lines: std.ArrayList(files.FstabEntry) = .empty;
    for (layout.extra) |x| try lines.append(arena, x.fstab);
    try b.file("Write fstab", target ++ "/etc/fstab", try files.fstabWith(arena, a.root_fs, layout.root_uuid, if (subvolumes) "defaults,noatime,subvol=@" else a.root_options, lines.items, layout.esp_uuid, esp_at), 0o644);
    if (snapshots and !a.system_snapshots) {
        try b.cmd("Create /etc/dksysconf", &.{ "mkdir", "-p", target ++ "/etc/dksysconf" });
        try b.file("Turn system snapshots off", target ++ "/etc/dksysconf/snapshots.toml", "enabled = \"no\"\n", 0o644);
    }

    // 5. Identity
    try b.file("Set the hostname", target ++ "/etc/hostname", try files.hostnameFile(arena, a.hostname), 0o644);
    try b.file("Write hosts", target ++ "/etc/hosts", try files.hosts(arena, a.hostname, a.domain), 0o644);
    try b.cmd("Set the timezone", &.{
        "ln",                                                  "-sf",
        try b.fmt("../usr/share/zoneinfo/{s}", .{a.timezone}), target ++ "/etc/localtime",
    });
    if (a.keymap) |km| {
        // The Ctrl+AltGr+Fn map comes with kbd r15: named only when the image has it.
        const fn_map = target ++ files.fn_map;
        try b.fileWhen("Write the console keymap service (with the Ctrl+AltGr+Fn map)", target ++ "/etc/dinit.d/keymap", try files.keymapService(arena, km, true), 0o644, .{ .exists = &.{fn_map} });
        try b.fileWhen("Write the console keymap service", target ++ "/etc/dinit.d/keymap", try files.keymapService(arena, km, false), 0o644, .{ .none_of = &.{fn_map} });
        try b.cmd("Start the keymap service at boot", &.{ "ln", "-sf", "../keymap", target ++ "/etc/dinit.d/boot.d/keymap" });
    }
    try b.cmd("Remove the machine id (first boot makes a new one)", &.{ "rm", "-f", target ++ "/etc/machine-id" });

    try planSelinuxEarly(b, a, layout.esp_dev != null, esp_at, b.mounts);

    // 6. Users
    // The user tools need the new system's /proc. The image's libacl needs it to copy a file's permissions: without it
    // `useradd -m` leaves the first default file empty, copies no more, and still reports success. Under SELinux,
    // libselinux (set up before shadow's -R chroot, so it sees SELinux on) gives the new /etc/shadow its label through
    // /proc/self/attr/fscreate in the target: without it chpasswd fails with "Authentication token manipulation error".
    try b.cmd("Make the new system's /proc directory", &.{ "mkdir", "-p", target ++ "/proc" });
    try b.cmd("Mount /proc for the user tools", &.{ "mount", "-t", "proc", "proc", target ++ "/proc" });
    try b.cmdStdin("Set the root password", chpasswdArgv(a.root_pw), try b.fmt("root:{s}\n", .{pwText(a.root_pw)}), true);
    // Before `useradd`: the chosen name may be the live user's.
    if (p.live_user.len > 0) try b.cmd("Remove the live disc's user", &.{ "userdel", "-R", target, "-r", p.live_user });
    // useradd fails on a group that is not there (a custom image); -f makes groupadd succeed when it is.
    for (user_groups) |g| try b.cmd(try b.fmt("Make sure the group {s} exists", .{g}), &.{ "groupadd", "-R", target, "-r", "-f", g });
    // A home directory that was already there (a kept root or /home) is left as it is by useradd.
    var kept_home = a.partitioning == .existing and !a.format_root;
    for (layout.extra) |x| if (x.mount.kept and std.mem.eql(u8, x.mount.at, "/home")) {
        kept_home = true;
    };
    try planUser(b, a.user, a.user_pw, a.user_admin, kept_home);
    for (a.extra_users) |u| try planUser(b, u.name, u.pw, u.admin, kept_home);
    // A new filesystem belongs to root. A data drive is given to the first user; a kept one is left as it is.
    for (layout.extra) |x| if (x.format != null and !x.swap and !mounts_mod.systemMount(x.mount.at))
        try b.cmd(try b.fmt("Give {s} to {s}", .{ x.mount.at, a.user }), &.{ "chroot", target, "chown", a.user, x.mount.at });
    try b.cmd("Unmount /proc again", &.{ "umount", target ++ "/proc" });
    // The image logs the live user in on tty1 by itself (`agetty --autologin <user>` in /etc/dinit.d/tty1). In the new
    // system that user is gone (or is the chosen user, who now has a password): a plain login prompt instead.
    if (p.live_user.len > 0) try b.steps.append(arena, .{
        .desc = "Turn off the live disc's automatic login on tty1",
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "sed", "-i", try b.fmt("s| --autologin {s} | |", .{p.live_user}), target ++ "/etc/dinit.d/tty1" }) } },
        .when = .{ .exists = &.{target ++ "/etc/dinit.d/tty1"} },
        .soft = true,
    });

    // The live disc's autoinstall service (and its boot.d link) has no business on an installed system.
    try b.cmd("Remove the live disc's autoinstall service", &.{ "rm", "-f", target ++ "/etc/dinit.d/dkinstall-auto", target ++ "/etc/dinit.d/boot.d/dkinstall-auto", target ++ "/usr/lib/dinit.d/dkinstall-auto" });

    try planGreetd(b);

    // The log of the `filesystems` service is opened before it mounts anything: with a separate /var or /var/log it
    // would stay on the root, hidden under that mount. In /run (like rootrw's) it can be read when a mount fails.
    for (layout.extra) |x| if (std.mem.eql(u8, x.mount.at, "/var") or std.mem.eql(u8, x.mount.at, "/var/log")) {
        try b.steps.append(arena, .{
            .desc = "Log the boot's mounting to /run, where a separate /var can't hide it",
            .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "sh", "-c", "[ -f \"$2\" ] || cp \"$1\" \"$2\"; sed -i 's|^logfile = /var/log/dinit-filesystems.log$|logfile = /run/dinit-filesystems.log|' \"$2\"", "sh", target ++ "/usr/lib/dinit.d/filesystems", target ++ "/etc/dinit.d/filesystems" }) } },
            .when = .{ .any_of = &.{ target ++ "/usr/lib/dinit.d/filesystems", target ++ "/etc/dinit.d/filesystems" } },
        });
        break;
    };

    // 7. sudo
    const sudo_new = target ++ "/etc/sudoers.d/00-wheel.new";
    try b.file("Write the sudo policy", sudo_new, files.sudoers_wheel, 0o440);
    try b.cmd("Check the sudo policy", &.{ "visudo", "-c", "-f", sudo_new });
    try b.cmd("Install the sudo policy", &.{ "mv", "-f", sudo_new, target ++ "/etc/sudoers.d/00-wheel" });

    // 7a. The installed system's own repositories, when the image names them (before the packages step, which may
    // add the repository medium to the file).
    try b.steps.append(arena, .{
        .desc = "Use the image's target-repositories as /etc/apk/repositories",
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "cp", "-f", target_repositories, target ++ "/etc/apk/repositories" }) } },
        .when = .{ .exists = &.{target_repositories} },
        .soft = true,
    });

    // 7b. Extra packages from a repository medium
    try planRepoPackages(b, p, a, kernel);

    // zfs-kmod is built for one exact kernel and holds its upgrades back: a system that does not use ZFS goes
    // without it (before dksysconf's module index and the initramfs).
    if (!usesZfs(p, a, disk)) try b.steps.append(arena, .{
        .desc = "Remove ZFS, which this system does not use (the zfs package brings it back)",
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "sh", "-c", remove_zfs, "sh", target }) } },
        .when = .{ .exists = &.{target ++ "/usr/sbin/zpool"} },
        .soft = true,
    });

    // 7b0. What only the live disc needed, and the boot loaders not chosen (before dksysconf and the initramfs).
    var gone: std.ArrayList([]const u8) = .empty;
    try gone.appendSlice(arena, &.{ "sh", "-c", remove_unused, "sh", target });
    for ([_][]const u8{ "rescue-tools", "dkinstaller", "live-initramfs" }) |n| if (!hasName(a.packages, n)) try gone.append(arena, n);
    for (unusedLoaders(loader, p.firmware)) |n| if (!hasName(a.packages, n)) try gone.append(arena, n);
    if (layout.luks == null and !hasName(a.packages, "cryptsetup-initramfs")) try gone.append(arena, "cryptsetup-initramfs");
    // With ZFS, the kernels its module is not built for: they could not mount the pools. (Without ZFS, removing zfs
    // above took the kernel that came only for it, linux-zfs, which only zfs depends on.)
    if (zfs_kernel != null) for (p.kernels) |k| if (!k.zfs and !hasName(a.packages, k.package)) try gone.append(arena, k.package);
    try b.steps.append(arena, .{
        .desc = "Remove the live disc's own packages, the boot loaders not chosen and a kernel not used",
        .action = .{ .command = .{ .argv = gone.items } },
        .when = .{ .exists = &.{target ++ "/usr/lib/apk/db/installed"} },
        .soft = true,
    });
    try b.cmd("Remove the installer's settings from the new system", &.{ "rm", "-rf", target ++ "/etc/dkinstaller" });

    // 7b1. Databases and caches for what is now installed: before the initramfs (module index) and the labelling.
    // `--root` leaves out the tasks that need a running system.
    try bindMounts(b);
    try b.steps.append(arena, .{
        .desc = "Set up the new system's caches and databases (dksysconf; this can take a few minutes)",
        // dksysconf colours even into a pipe (for apk); here the output is shown with control characters replaced
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "dksysconf", "--color=never", "--root", target, "run", "--all" }) } },
        // The new system is a copy of the live one, so what it has is here to run.
        .when = .{ .any_of = &dksysconf_paths },
        .soft = true,
    });
    try unbindMounts(b);

    // 7b2. The issue text: the live system's /etc/dkinstaller/target-issue, if it has one, becomes the installed
    // /etc/issue (after the packages, so nothing overwrites it). Without the file nothing is written and the
    // base-files default stays.
    try b.steps.append(arena, .{
        .desc = "Use the image's target-issue as /etc/issue",
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "cp", "-f", target_issue, target ++ "/etc/issue" }) } },
        .when = .{ .exists = &.{target_issue} },
        .soft = true,
    });

    // 7c. Services, SSH, NTP, firewall
    try planConfig(b, p, a);
    if (zfs_service) |sv| {
        try b.cmd("Create /etc/dinit.d/boot.d", &.{ "mkdir", "-p", target ++ "/etc/dinit.d/boot.d" });
        try b.cmd("Start the zfs service at boot (it mounts the datasets)", &.{ "ln", "-sfn", try sv.linkTarget(arena), target ++ "/etc/dinit.d/boot.d/zfs" });
    }
    // Network files are soft (SPEC.md 5.8): a failure warns, the install goes on.
    const first_net = b.steps.items.len;
    try planNetwork(b, p, a, ids);
    for (b.steps.items[first_net..]) |*s| s.soft = true;
    if (a.post.len > 0) try bindMounts(b);
    for (a.post) |cmd| {
        try b.steps.append(arena, .{
            .desc = try b.fmt("Post-install command: {s}", .{cmd}),
            .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "chroot", target, "/bin/sh", "-c", cmd }) } },
            .soft = true,
        });
    }
    if (a.post.len > 0) try unbindMounts(b);

    // 7d. The initramfs, before the boot loader looks for it
    const needs_initramfs = layout.luks != null or layout.zfs or moduleRoot(p, a.root_fs);
    try planInitramfs(b, kernel, release, needs_initramfs);

    // 8. Bootloader
    switch (loader) {
        .dklilo => try planDklilo(b, p, a, layout, disk, kernel, needs_initramfs),
        .grub => try planGrub(b, p, layout, disk),
        .@"systemd-boot" => try planSystemdBoot(b, p, layout, disk),
    }

    // 9. Finish
    try planSelinux(b, a, layout.esp_dev != null, esp_at, b.mounts);
    // After everything that can warn, so the copy holds it. (The copy itself is not labelled
    // by the `setfiles` run above.)
    try b.cmd("Create /var/log on the new system", &.{ "mkdir", "-p", target ++ "/var/log" });
    try b.cmd(copy_log_desc, &.{ "cp", log_path, target_log });
    try b.cmd("Check the install log was kept on the new system", &.{ "test", "-s", target_log });
    try b.cmd("Flush to disk", &.{"sync"});
    if (layout.esp_dev != null) try b.cmd("Unmount the EFI System Partition", &.{ "umount", esp_mnt });
    var i = layout.extra.len;
    while (i > 0) {
        i -= 1;
        if (layout.extra[i].fstab_only) continue;
        const at = layout.extra[i].mount.at;
        try b.cmd(try b.fmt("Unmount {s}", .{at}), &.{ "umount", try b.fmt("{s}{s}", .{ target, at }) });
    }
    // A pool that is not exported still belongs to the live system, and the first boot refuses it.
    if (layout.zfs) try b.cmd("Export the ZFS pool", &.{ "zpool", "export", zfs_pool }) else try b.cmd("Unmount the root filesystem", &.{ "umount", target });
    if (layout.luks) |l| {
        try b.cmd("Close the encrypted root", &.{ "cryptsetup", "close", l.name });
        b.softenLast();
    }
}

/// `sh -c` script for a desktop live image's greetd config `$1`: removes `[initial_session]` (a
/// login without a password). /etc/issue is not touched: the image build tool supplies the
/// installed system's own.
pub const greetd_cleanup =
    \\if grep -q '^[[:space:]]*\[initial_session\]' "$1"; then
    \\  sed -i '/^[[:space:]]*\[initial_session\]/,/^[[:space:]]*\[/{/^[[:space:]]*\[initial_session\]/d;/^[[:space:]]*\[/!d;}' "$1" || exit 1
    \\fi
;

/// `sed` expression that takes the `nullok` option (empty passwords allowed) out of a PAM file.
pub const pam_no_nullok = "/^[[:space:]]*#/!s/[[:space:]]nullok\\(_secure\\)\\{0,1\\}\\([[:space:]]\\|$\\)/\\2/g";

/// The live desktop's login settings must not reach the installed system. Not soft: leaving
/// them lets someone in without a password.
fn planGreetd(b: *Builder) !void {
    const cfg = target ++ "/etc/greetd/config.toml";
    const pam = target ++ "/etc/pam.d/greetd";
    try b.steps.append(b.arena, .{
        .desc = "Turn off the live disc's automatic graphical login",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "sh", "-c", greetd_cleanup, "sh", cfg }) } },
        .when = .{ .exists = &.{cfg} },
    });
    try b.steps.append(b.arena, .{
        .desc = "Stop the graphical login accepting empty passwords",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "sed", "-i", pam_no_nullok, pam }) } },
        .when = .{ .exists = &.{pam} },
    });
}

/// Where the kernel files wait while the ESP is mounted over /boot (systemd-boot).
const boot_stash = "/run/dkrescue-install/boot-stash";

/// What the boot loader installers that run in the new system need: /dev, /proc and /sys
/// (the last carries the EFI variables).
fn bindMounts(b: *Builder) !void {
    try b.cmd("Prepare the new system's /dev, /proc and /sys", &.{ "mkdir", "-p", target ++ "/dev", target ++ "/proc", target ++ "/sys" });
    try b.cmd("Bind /dev into the new system", &.{ "mount", "--bind", "/dev", target ++ "/dev" });
    try b.cmd("Mount /proc in the new system", &.{ "mount", "-t", "proc", "proc", target ++ "/proc" });
    try b.cmd("Bind /sys into the new system", &.{ "mount", "--rbind", "/sys", target ++ "/sys" });
    // Without this, unmounting the copy can unmount the live system's own submounts.
    try b.cmd("Keep unmounts there from reaching the live system", &.{ "mount", "--make-rslave", target ++ "/sys" });
}

fn unbindMounts(b: *Builder) !void {
    try b.cmd("Unmount /sys from the new system", &.{ "umount", "-R", target ++ "/sys" });
    try b.cmd("Unmount /proc from the new system", &.{ "umount", target ++ "/proc" });
    try b.cmd("Unmount /dev from the new system", &.{ "umount", target ++ "/dev" });
}

const user_groups = [_][]const u8{ "wheel", "video", "render", "audio", "input", "cdrom", "plugdev", "dialout", "lp", "kvm" };
const user_groups_csv = blk: {
    var s: []const u8 = user_groups[0];
    for (user_groups[1..]) |g| s = s ++ "," ++ g;
    break :blk s;
};

/// `useradd` (with /proc mounted by the caller), the default-files check and the password for one user. Only
/// administrators are in the wheel group (sudo); everyone else gets the device groups.
fn planUser(b: *Builder, name: []const u8, pw: answers_mod.Password, admin: bool, kept_home: bool) !void {
    const arena = b.arena;
    const groups = if (admin) user_groups_csv else user_groups_csv["wheel,".len..];
    try b.cmd(try b.fmt("Create the user {s}", .{name}), &.{ "useradd", "-R", target, "-m", "-G", groups, "-s", "/usr/bin/dksh", name });
    if (!kept_home) try b.steps.append(arena, .{
        .desc = try b.fmt("Check that the default files reached the home directory of {s}", .{name}),
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "sh", "-c", check_skel, "sh", target ++ "/etc/skel", try b.fmt("{s}/home/{s}", .{ target, name }) }) } },
        .when = .{ .exists = &.{target ++ "/etc/skel"} },
        .soft = true,
    });
    try b.cmdStdin(try b.fmt("Set the password of {s}", .{name}), chpasswdArgv(pw), try b.fmt("{s}:{s}\n", .{ name, pwText(pw) }), true);
}

const dkinitramfs_paths = [_][]const u8{ target ++ "/usr/sbin/dkinitramfs", target ++ "/usr/bin/dkinitramfs" };
const dksysconf_paths = [_][]const u8{ target ++ "/usr/sbin/dksysconf", target ++ "/usr/bin/dksysconf" };

/// Whether the kernel can mount this root only with the module the initramfs loads.
fn moduleRoot(p: Probe, root_fs: fs_mod.Fs) bool {
    const sym = fs_mod.info(root_fs).kernel_symbol orelse return false;
    return !hasName(p.kernel_builtin, sym);
}

/// `/boot/initrd.img-<kernel>` from the `dkinitramfs` package, when the live image has it. Unless it is
/// required, a failure is only a warning: the system boots without one (root=PARTUUID).
/// `release` is the kernel's module directory, when the image's manifests name it (without it, dkinitramfs takes
/// the running kernel's, or the newest).
fn planInitramfs(b: *Builder, kernel: []const u8, release: ?[]const u8, required: bool) !void {
    try bindMounts(b);
    const name = kernel["vmlinuz-".len..];
    const argv: []const []const u8 = if (release) |r| &.{ "chroot", target, "dkinitramfs", "--release", r, "--name", name } else &.{ "chroot", target, "dkinitramfs", "--name", name };
    try b.steps.append(b.arena, .{
        .desc = "Make the initramfs",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, argv) } },
        // An encrypted, ZFS or module root can't be mounted without it: then it has to be there and work.
        .when = if (required) .{} else .{ .any_of = &dkinitramfs_paths },
        .soft = !required,
    });
    if (required) try b.cmd("Check the initramfs was made", &.{ "test", "-s", try b.fmt("{s}/boot/initrd.img-{s}", .{ target, kernel["vmlinuz-".len..] }) });
    try unbindMounts(b);
}

fn planDklilo(b: *Builder, p: Probe, a: Answers, layout: Layout, disk: Disk, kernel: []const u8, needs_initramfs: bool) BuildError!void {
    const arena = b.arena;
    var boot_part: ?PlannedMount = null;
    for (layout.extra) |x| if (std.mem.eql(u8, x.mount.at, "/boot")) {
        boot_part = x;
    };
    // The microcode image is in /boot only when the live image carries cpu-microcode (x86_64).
    const ucode = target ++ files.microcode_img;
    const win = windows.startable(p, disk, b.windows_lost);
    // The initramfs is there only when the live image has dkinitramfs and it worked (planInitramfs).
    const ird_name = try b.fmt("initrd.img-{s}", .{kernel["vmlinuz-".len..]});
    const ird = try b.fmt("{s}/boot/{s}", .{ target, ird_name });
    const sep = boot_part != null;
    // These lists hold the run-time string `ird`, so `&.{ ... }` would point into this function's stack, which is gone when the
    // plan runs (rc.4 panicked on it); they are made in the arena instead.
    const only_ucode = try arena.dupe([]const u8, &.{ucode});
    const only_ird = try arena.dupe([]const u8, &.{ird});
    const both = try arena.dupe([]const u8, &.{ ucode, ird });
    const conf = target ++ "/boot/dklilo.conf";
    var boot: files.Boot = .{
        .kernel = kernel,
        .root = if (layout.zfs) "ZFS=" ++ zfs_root else if (layout.luks) |l| try b.fmt("/dev/mapper/{s}", .{l.name}) else try b.fmt("PARTUUID={s}", .{layout.root_partuuid}),
        .root_args = try b.fmt("{s}{s}", .{
            if (layout.luks) |l| try b.fmt(" rd.luks.uuid={s}", .{l.uuid}) else "",
            if (layout.subvolumes) " rootflags=subvol=@" else "",
        }),
        .separate_boot = sep,
        .windows = win,
        .selinux = p.selinux,
        .text_login = a.text_login_entry,
        .microcode = true,
        .initrd = ird_name,
    };
    try b.fileWhen("Write dklilo.conf (with CPU microcode and initramfs)", conf, try files.dkliloConf(arena, boot), 0o644, .{ .exists = both });
    boot.microcode = false;
    try b.fileWhen("Write dklilo.conf (with initramfs)", conf, try files.dkliloConf(arena, boot), 0o644, .{ .exists = only_ird, .none_of = only_ucode });
    // A root that needs the initramfs never gets an entry without it.
    if (!needs_initramfs) {
        boot.initrd = null;
        try b.fileWhen("Write dklilo.conf", conf, try files.dkliloConf(arena, boot), 0o644, .{ .none_of = both });
        boot.microcode = true;
        try b.fileWhen("Write dklilo.conf (with CPU microcode)", conf, try files.dkliloConf(arena, boot), 0o644, .{ .exists = only_ucode, .none_of = only_ird });
    }
    try b.steps.append(arena, .{
        .desc = "Show the boot splash (plymouth) on the default boot entry",
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "sed", "-i", "/ quiet\"$/s/\"$/ splash\"/", conf }) } },
        .when = .{ .exists = &.{target ++ "/usr/sbin/plymouthd"} },
        .soft = true,
    });
    switch (p.firmware) {
        .uefi => {
            const esp = layout.esp_dev.?;
            // dklilo takes the ESP as a mounted directory and finds the device itself.
            const esp_mnt = target ++ "/boot/efi";
            const has_boot = if (layout.esp_fresh) false else (espBootx64(p, disk, esp));
            if (p.efivars_rw) {
                // The removable-media loader first: with it in place, a firmware that refuses the
                // boot entry only earns a warning.
                if (!has_boot) try b.cmd("Install dklilo as the removable-media loader", &.{ "dklilo", "install-uefi", "--yes", "--removable", esp_mnt });
                try b.cmd("Install dklilo (UEFI boot entry)", &.{ "dklilo", "install-uefi", "--yes", esp_mnt });
                if (!has_boot) b.softenLast();
            } else if (!has_boot) {
                try b.cmd("Install dklilo as the removable-media loader (efivars not writable)", &.{ "dklilo", "install-uefi", "--yes", "--removable", esp_mnt });
            } else {
                return b.refuse("efivars is not writable and the ESP already has \\EFI\\BOOT\\BOOTX64.EFI (or could not be checked for it), which is never replaced: nothing to install", .{});
            }
        },
        // With a separate /boot, say which partition has dklilo.conf: dklilo's own guess looks
        // at what the live system has mounted at /boot.
        .bios => if (boot_part) |x|
            try b.cmd("Install dklilo (BIOS)", &.{ "dklilo", "install-bios", "--yes", "--config-partition", try b.fmt("{d}", .{x.number.?}), disk.path })
        else
            try b.cmd("Install dklilo (BIOS)", &.{ "dklilo", "install-bios", "--yes", disk.path }),
    }
    try b.cmd("Check dklilo.conf", &.{ "dklilo", "check", target ++ "/boot/dklilo.conf" });
}

/// GRUB, installed from inside the new system. The kernel is given root=PARTUUID, which it
/// resolves with or without an initramfs (update-grub adds initrd.img-* when there is one).
fn planGrub(b: *Builder, p: Probe, layout: Layout, disk: Disk) BuildError!void {
    const arena = b.arena;
    try b.cmd("GRUB: make /etc/default/grub.d", &.{ "mkdir", "-p", target ++ "/etc/default/grub.d" });
    try b.file("GRUB: boot by partition id (PARTUUID works with or without an initramfs)", target ++ "/etc/default/grub.d/50-dkrescue-install.cfg", files.grub_dropin, 0o644);
    try bindMounts(b);
    // udev's device database, for the programs update-grub runs (os-prober among them). Only
    // this part of /run, read-only: the rest is the live system's, and the target is inside it.
    const udev: Condition = .{ .exists = &.{"/run/udev"} };
    const udev_at = target ++ "/run/udev";
    try b.cmd("GRUB: make /run/udev in the new system", &.{ "mkdir", "-p", udev_at });
    b.steps.items[b.steps.items.len - 1].when = udev;
    try b.cmd("GRUB: bind /run/udev into the new system, read-only", &.{ "mount", "--bind", "-o", "ro", "/run/udev", udev_at });
    b.steps.items[b.steps.items.len - 1].when = udev;
    switch (p.firmware) {
        .uefi => {
            const esp = layout.esp_dev.?;
            const has_boot = if (layout.esp_fresh) false else (espBootx64(p, disk, esp));
            const efi: []const []const u8 = &.{ "chroot", target, "grub-install", "--target=x86_64-efi", "--efi-directory=/boot/efi", "--bootloader-id=FenrirOS" };
            const removable: []const []const u8 = &.{ "chroot", target, "grub-install", "--target=x86_64-efi", "--efi-directory=/boot/efi", "--removable" };
            if (p.efivars_rw) {
                // Without efibootmgr grub-install can't make a boot entry. With no removable-media
                // loader beside it, nothing would start the new system: say so before the install.
                if (has_boot and !hasName(p.tools, "efibootmgr"))
                    return b.refuse("GRUB needs efibootmgr to add a UEFI boot entry, and the live disc doesn't have it", .{});
                if (!has_boot) try b.cmd("Install GRUB as the removable-media loader", removable);
                try b.cmd("Install GRUB (UEFI boot entry)", efi);
                if (!has_boot) b.softenLast();
            } else if (!has_boot) {
                try b.cmd("Install GRUB as the removable-media loader (efivars not writable)", removable);
            } else {
                return b.refuse("efivars is not writable and the ESP already has \\EFI\\BOOT\\BOOTX64.EFI (or could not be checked for it), which is never replaced: nothing to install", .{});
            }
        },
        .bios => try b.cmd("Install GRUB (BIOS)", &.{ "chroot", target, "grub-install", "--target=i386-pc", "--recheck", disk.path }),
    }
    try b.cmd("Write grub.cfg", &.{ "chroot", target, "update-grub" });
    try b.cmd("GRUB: unmount /run/udev from the new system", &.{ "umount", udev_at });
    b.steps.items[b.steps.items.len - 1].when = udev;
    try unbindMounts(b);
    _ = arena;
}

/// `sh -c` script: every file under `$1` (the skeleton) is in `$2` (the new home), unchanged.
pub const check_skel =
    \\cd "$1" || exit 1
    \\exec find . -type f -exec sh -c 'h=$1; shift; r=0; for f; do cmp -s "$f" "$h/$f" || { echo "missing or incomplete in the new home: $f" >&2; r=1; }; done; exit $r' sh "$2" {} +
;

/// `sh -c` script: runs the command after `$1 $2` and puts the file `$1`, if there was one, back
/// as it was (saved at `$2`), whether or not the command worked.
pub const keep_file =
    \\f=$1 s=$2; shift 2
    \\had=; if [ -f "$f" ]; then cp "$f" "$s" || exit 1; had=1; fi
    \\"$@"; r=$?
    \\if [ -n "$had" ]; then cp "$s" "$f" || { echo "could not restore $f; it is saved at $s" >&2; exit 1; }; fi
    \\exit $r
;
const bootx64_saved = "/run/dkrescue-install/BOOTX64.EFI.kept";

/// systemd-boot, installed from inside the new system with the ESP as /boot.
fn planSystemdBoot(b: *Builder, p: Probe, layout: Layout, disk: Disk) BuildError!void {
    const arena = b.arena;
    try b.file("systemd-boot: boot by partition id (PARTUUID works with or without an initramfs)", target ++ "/etc/default/systemd-boot", try files.systemdBootDefaults(arena, layout.root_partuuid), 0o644);
    // A kept ESP may already have another system's BOOTX64.EFI, and `bootctl install` writes there.
    const keep = !layout.esp_fresh and espBootx64(p, disk, layout.esp_dev.?);
    if (keep and !p.efivars_rw) return b.refuse("efivars is not writable and the ESP already has \\EFI\\BOOT\\BOOTX64.EFI (or could not be checked for it), which is never replaced: nothing to install", .{});
    try bindMounts(b);
    const install: []const []const u8 = if (p.efivars_rw)
        &.{ "chroot", target, "bootctl", "install", "--esp-path=/boot" }
    else
        &.{ "chroot", target, "bootctl", "install", "--esp-path=/boot", "--no-variables" };
    var argv: std.ArrayList([]const u8) = .empty;
    if (keep) try argv.appendSlice(arena, &.{ "sh", "-c", keep_file, "sh", target ++ "/boot/EFI/BOOT/BOOTX64.EFI", bootx64_saved });
    try argv.appendSlice(arena, install);
    try b.cmd(if (!p.efivars_rw)
        "Install systemd-boot (efivars not writable: no boot entry)"
    else if (keep)
        "Install systemd-boot, keeping the ESP's own BOOTX64.EFI"
    else
        "Install systemd-boot", argv.items);
    try b.cmd("Write the boot entries", &.{ "chroot", target, "gen-systemd-boot" });
    try unbindMounts(b);
}

/// Where `setfiles` is looked for on the live system (which is what the new
/// system was copied from, so the target has it exactly when the live one does).
pub const setfiles_paths = [_][]const u8{ "/usr/sbin/setfiles", "/sbin/setfiles", "/usr/bin/setfiles", "/bin/setfiles" };
pub const selinux_config = target ++ "/etc/selinux/config";
/// The dinit service that loads the policy at boot: dinit-services 1-r27 and later keep it in /usr/lib/dinit.d, older ones in /etc/dinit.d.
pub const selinux_service = target ++ "/usr/lib/dinit.d/selinux";
pub const selinux_service_etc = target ++ "/etc/dinit.d/selinux";
pub const selinux_file_contexts = target ++ "/etc/selinux/targeted/contexts/files/file_contexts";

/// SELinux: label the new root when the policy is installed in it. Fail-safe: a system
/// that is to be enforcing but could not be labelled would boot with unlabelled files
/// (no login, services denied), so when the mode is enforcing a failed or impossible
/// labelling falls back to SELINUX=permissive and asks for a relabel at the first boot.
/// The step itself stays soft, so the failure is reported on the final screen and in the
/// log. The kernel command line is left alone: SELinux is the kernel's default security
/// module and /etc/selinux/config decides the mode.
fn planSelinux(b: *Builder, a: Answers, esp_mounted: bool, esp_at: []const u8, extra: []const Extra) BuildError!void {
    var enforcing = false;
    // Switching the selinux service off is the same as asking for the mode disabled.
    const service_off = hasName(a.services_disable, "selinux");
    if (service_off) if (a.selinux) |m| if (m != .disabled) return b.refuse("selinux = \"{s}\" needs the selinux service, which is in the services to disable", .{@tagName(m)});
    const wanted: ?answers_mod.SelinuxMode = if (service_off) .disabled else a.selinux;
    if (wanted) |mode| {
        try b.steps.append(b.arena, .{
            .desc = try b.fmt("SELinux mode: {s} (/etc/selinux/config)", .{@tagName(mode)}),
            .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "sed", "-i", try b.fmt("s/^SELINUX=.*/SELINUX={s}/", .{@tagName(mode)}), selinux_config }) } },
            .when = .{ .exists = &.{selinux_config} },
            .soft = true,
        });
        // Nothing to label when SELinux is off.
        if (mode == .disabled) return;
        enforcing = mode == .enforcing;
    }
    const policy = [_][]const u8{ selinux_config, selinux_file_contexts };
    // The policy is only loaded when the image's `selinux` service runs (dinit-services r17: `load_policy -i`, mode
    // from SELINUX= or enforcing= on the command line; it does nothing when SELinux is off, and always exits 0).
    // Without it every mode is a label on a file: link it into boot.d (udevd waits for it as well), and say so when
    // the image has the policy but not the service.
    try b.steps.append(b.arena, .{
        .desc = "SELinux: start the selinux service at boot (it loads the policy)",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "ln", "-sf", "/usr/lib/dinit.d/selinux", target ++ "/etc/dinit.d/boot.d/selinux" }) } },
        .when = .{ .exists = &.{ selinux_config, selinux_file_contexts }, .any_of = &.{ selinux_service, selinux_service_etc } },
        .soft = true,
    });
    try b.steps.append(b.arena, .{
        .desc = "SELinux: the image has the policy but no selinux service (dinit-services r17 or later), so nothing loads it at boot and the mode has no effect",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{"false"}) } },
        .when = .{ .exists = &policy, .none_of = &.{ selinux_service, selinux_service_etc } },
        .soft = true,
    });
    var argv: std.ArrayList([]const u8) = .empty;
    // Enforcing: `sh -c` runs setfiles and, if it fails, drops to permissive.
    if (enforcing) try argv.appendSlice(b.arena, &.{ "sh", "-c", selinux_fallback_script, "sh" });
    try argv.appendSlice(b.arena, try labelArgv(b, esp_mounted, esp_at, extra));
    try b.steps.append(b.arena, .{
        .desc = if (enforcing) "SELinux: label the new system (only when its policy is installed); on failure the system is set permissive" else "SELinux: label the new system (only when its policy is installed)",
        .action = .{ .command = .{ .argv = argv.items } },
        .when = .{ .exists = &policy, .any_of = &setfiles_paths },
        .soft = true,
    });
    // Policy present but no setfiles anywhere: the first boot relabels. Enforcing would
    // meanwhile leave everything unlabelled, so it is set permissive until then.
    if (enforcing) try b.steps.append(b.arena, .{
        .desc = "SELinux: no setfiles here, set permissive (enforcing needs labels)",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "sed", "-i", "s/^SELINUX=.*/SELINUX=permissive/", selinux_config }) } },
        .when = .{ .exists = &policy, .none_of = &setfiles_paths },
        .soft = true,
    });
    try b.steps.append(b.arena, .{
        .desc = "SELinux: no setfiles here, ask for a relabel at the first boot",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "touch", target ++ "/.autorelabel" }) } },
        .when = .{ .exists = &policy, .none_of = &setfiles_paths },
        .soft = true,
    });
}

/// The `setfiles` command that labels the new system (its own /proc, /sys, /dev, /run, FAT
/// file systems and kept partitions other than /home left out; each other mounted file system named).
fn labelArgv(b: *Builder, esp_mounted: bool, esp_at: []const u8, extra: []const Extra) BuildError![]const []const u8 {
    // Mount points of the target's own pseudo filesystems and the FAT ESP
    // (no xattrs there) are not labelled.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(b.arena, &.{ "setfiles", "-F", "-r", target });
    const skip = [_][]const u8{ "/proc", "/sys", "/dev", "/run" };
    for (skip) |d| try argv.appendSlice(b.arena, &.{ "-e", try b.fmt("{s}{s}", .{ target, d }) });
    if (esp_mounted) try argv.appendSlice(b.arena, &.{ "-e", try b.fmt("{s}{s}", .{ target, esp_at }) });
    // A kept partition's labels are its owner's business; /home is labelled, so that this system can use it.
    for (extra) |x| if (x.fat or (x.kept and !std.mem.eql(u8, x.at, "/home"))) try argv.appendSlice(b.arena, &.{ "-e", try b.fmt("{s}{s}", .{ target, x.at }) });
    try argv.appendSlice(b.arena, &.{ selinux_file_contexts, target });
    // setfiles stops where another filesystem is mounted, so each one is named. Not the FAT ones (no labels) or the
    // kept ones left alone above.
    for (extra) |x| if (!x.fat and !(x.kept and !std.mem.eql(u8, x.at, "/home"))) try argv.appendSlice(b.arena, &.{try b.fmt("{s}{s}", .{ target, x.at })});
    for (b.datasets) |ds| try argv.appendSlice(b.arena, &.{try b.fmt("{s}{s}", .{ target, ds.at })});
    return argv.items;
}

/// Needed by the early label step: the new system's policy, and SELinux active in the live system.
const early_label_needs = [_][]const u8{ selinux_config, selinux_file_contexts, "/sys/fs/selinux/enforce" };

/// SELinux, before the users are made: when the live system runs SELinux, `chpasswd`, `useradd`,
/// `userdel` and `groupadd` run confined (passwd_t, useradd_t, groupadd_t) and may only read labelled
/// files; the copy from the image has no labels, so PAM could not read the new system's /usr/lib/pam.d
/// or its modules ("pam_chauthtok() failed ... Module is unknown") and the passwords were not set.
/// The copy is labelled here and again at the end, for the files made in between.
fn planSelinuxEarly(b: *Builder, a: Answers, esp_mounted: bool, esp_at: []const u8, extra: []const Extra) BuildError!void {
    if (hasName(a.services_disable, "selinux")) return;
    if (a.selinux) |m| if (m == .disabled) return;
    try b.steps.append(b.arena, .{
        .desc = "SELinux: label the copied system before the users are made (the live system's SELinux lets the user tools read labelled files only)",
        .action = .{ .command = .{ .argv = try labelArgv(b, esp_mounted, esp_at, extra) } },
        .when = .{ .exists = &early_label_needs, .any_of = &setfiles_paths },
        .soft = true,
    });
}

/// Run by the enforcing label step: the arguments are the setfiles command. A failure
/// writes SELINUX=permissive and /.autorelabel, then still fails so it is reported.
const selinux_fallback_script = "\"$@\" || { sed -i 's/^SELINUX=.*/SELINUX=permissive/' " ++ selinux_config ++ "; touch " ++ target ++ "/.autorelabel; exit 1; }";

const SvcChange = struct { name: []const u8, on: bool };

fn setSvc(b: *Builder, list: *std.ArrayList(SvcChange), name: []const u8, on: bool) !void {
    for (list.items) |*c| if (std.mem.eql(u8, c.name, name)) {
        c.on = on;
        return;
    };
    try list.append(b.arena, .{ .name = name, .on = on });
}

/// The sshd drop-in the installer writes (sshd_config is not rewritten; its
/// `Include /etc/ssh/sshd_config.d/*.conf` reads this first, and sshd keeps
/// the first value it sees).
pub fn sshdDropIn(arena: Allocator, ssh: answers_mod.Ssh) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\# Written by the installer.
        \\PermitRootLogin {s}
        \\PasswordAuthentication {s}
        \\
    , .{ @tagName(ssh.root_login), if (ssh.password_auth) "yes" else "no" });
}

fn isNetService(name: []const u8) bool {
    for (probe_mod.net_service_names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Whether a service starts at boot once the changes are made.
fn svcOn(p: Probe, changes: []const SvcChange, name: []const u8) bool {
    var on = if (probe_mod.findService(p.services, name)) |sv| sv.enabled else false;
    for (changes) |c| if (std.mem.eql(u8, c.name, name)) {
        on = c.on;
    };
    return on;
}

/// The seat: seatd or elogind, never both (they take the same display and input devices and fight over them;
/// greetd starts after either and starts neither). The one that is on is written to /etc/dksysconf/seat, and
/// dksysconf's seat-select (when the image has it) makes greetd's PAM file match it: pam_elogind with elogind only.
fn planSeat(b: *Builder, p: Probe, changes: []const SvcChange) BuildError!void {
    const seatd = svcOn(p, changes, "seatd");
    const elogind = svcOn(p, changes, "elogind");
    if (seatd and elogind) return b.refuse("seatd and elogind can't both start at boot: they fight over the screen and input devices. Switch one off", .{});
    if (!seatd and !elogind) return;
    try b.cmd("Create /etc/dksysconf", &.{ "mkdir", "-p", target ++ "/etc/dksysconf" });
    try b.file("Record the seat service (seat-choice)", target ++ "/etc/dksysconf/seat", if (seatd) "seatd\n" else "elogind\n", 0o644);
    try b.steps.append(b.arena, .{
        .desc = "Make greetd's PAM file match the seat (seat-select apply)",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "chroot", target, "/usr/libexec/dksysconf/seat-select", "apply" }) } },
        .when = .{ .exists = &.{target ++ "/usr/libexec/dksysconf/seat-select"} },
        .soft = true,
    });
}

/// dinit services (the Services, NTP and firewall screens, SSH's enable box)
/// and the SSH configuration. A service is enabled by the link the image step
/// makes (dkbuild image.zig), disabled by removing it.
fn planConfig(b: *Builder, p: Probe, a: Answers) BuildError!void {
    const arena = b.arena;
    var changes: std.ArrayList(SvcChange) = .empty;
    const net_mode: ?answers_mod.NetMode = if (a.network) |n| n.mode else null;
    // The image's services.d defaults come first; everything below overrides them.
    for (p.services) |sv| if (sv.preset) |on| {
        if (net_mode != .@"manual-shell" or !isNetService(sv.name)) try setSvc(b, &changes, sv.name, on);
    };
    for (p.bad_service_defaults) |why| try b.steps.append(arena, .{
        .desc = try b.fmt("Service defaults ignored: {s}", .{why}),
        .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{"false"}) } },
        .soft = true,
    });
    // Manual: the network services are off. Manual-shell: the user's session
    // decides, the installer leaves them alone.
    if (net_mode == .manual) for (probe_mod.net_service_names) |n| {
        if (probe_mod.findService(p.services, n) != null) try setSvc(b, &changes, n, false);
    };
    for (a.services_enable) |n| if (net_mode != .@"manual-shell" or !isNetService(n)) try setSvc(b, &changes, n, true);
    for (a.services_disable) |n| if (net_mode != .@"manual-shell" or !isNetService(n)) try setSvc(b, &changes, n, false);
    if (a.firewall) |on| {
        if (probe_mod.findService(p.services, "firewalld") == null) return b.refuse("firewall was chosen but the image has no firewalld service", .{});
        try setSvc(b, &changes, "firewalld", on);
    }
    if (a.ntp) |on| {
        const svc = probe_mod.ntpService(p.services) orelse return b.refuse("NTP was chosen but the image has no NTP service (chronyd, ntpd, openntpd, ntpsec)", .{});
        try setSvc(b, &changes, svc.name, on);
    }
    if (a.ssh) |ssh| {
        if (probe_mod.findService(p.services, "sshd") == null) return b.refuse("SSH was chosen but the image has no sshd service", .{});
        if (ssh.enable) |on| try setSvc(b, &changes, "sshd", on);
        for (ssh.authorized_keys) |k| if (!answers_mod.validPubKey(std.mem.trim(u8, k, " \t"))) return b.refuse("an authorized key is not an OpenSSH public key line", .{});
    }

    // Whether sshd starts at boot, wherever that was said: the image, [services] or [ssh].
    var ssh_on = if (probe_mod.findService(p.services, "sshd")) |sv| sv.enabled else false;
    for (changes.items) |c| if (std.mem.eql(u8, c.name, "sshd")) {
        ssh_on = c.on;
    };

    var boot_d = false;
    for (changes.items) |c| {
        const svc = probe_mod.findService(p.services, c.name) orelse return b.refuse("no such service in the image: {s}", .{c.name});
        if (!c.on and svc.core) return b.refuse("{s} is needed to boot and can't be switched off", .{c.name});
        if (c.on == svc.enabled) continue;
        if (c.on) if (svc.missing_dep) |dep| return b.refuse("{s} can't be enabled: it needs {s}, which the image does not have (dinit would stop at boot)", .{ c.name, dep });
        const link = try b.fmt("{s}/etc/dinit.d/boot.d/{s}", .{ target, c.name });
        if (c.on) {
            if (!boot_d) try b.cmd("Create /etc/dinit.d/boot.d", &.{ "mkdir", "-p", target ++ "/etc/dinit.d/boot.d" });
            boot_d = true;
            try b.cmd(try b.fmt("Enable the {s} service at boot", .{c.name}), &.{ "ln", "-sfn", try svc.linkTarget(arena), link });
        } else {
            try b.cmd(try b.fmt("Disable the {s} service at boot", .{c.name}), &.{ "rm", "-f", link });
        }
    }

    try planSeat(b, p, changes.items);

    const ssh = a.ssh orelse return;
    const given = ssh.authorized_keys.len > 0;
    const have_key = given or ssh.generate_key;
    // A generated key lets nobody in from outside: its private half exists only on the new system, unless it is
    // backed up to a stick as well.
    const reachable = given or (ssh.generate_key and ssh.key_backup != null);
    if (!ssh.password_auth and ssh_on and !reachable and !ssh.allow_lockout) {
        return if (ssh.generate_key)
            b.refuse("sshd would allow only keys, and the generated private key is only on the new system: nobody can log in over ssh until it is copied off at the console. Give a key, allow passwords, back the generated key up (key_backup), or confirm the lockout (allow_lockout)", .{})
        else
            b.refuse("sshd would allow only keys and no key is set up: nobody could log in over ssh. Give a key, allow passwords, or confirm the lockout", .{});
    }
    try b.file("Write the sshd drop-in", target ++ "/etc/ssh/sshd_config.d/10-dkinstall.conf", try sshdDropIn(arena, ssh), 0o644);
    // The image's sshd_config may not read the drop-in directory: add the line (once).
    try b.cmd("Make sshd_config read /etc/ssh/sshd_config.d (if it does not already)", &.{
        "sh", "-c", "grep -q '^Include /etc/ssh/sshd_config.d/' \"$1\" || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' \"$1\"", "sh", target ++ "/etc/ssh/sshd_config",
    });
    if (ssh_on) try b.cmd("Generate the ssh host keys", &.{ "ssh-keygen", "-A", "-f", target });
    if (have_key) {
        const home = try b.fmt("{s}/home/{s}", .{ target, a.user });
        const dir = try b.fmt("{s}/.ssh", .{home});
        const ak = try b.fmt("{s}/authorized_keys", .{dir});
        try b.cmd("Create the user's .ssh directory", &.{ "mkdir", "-p", "-m", "700", dir });
        if (given) {
            var text: std.ArrayList(u8) = .empty;
            for (ssh.authorized_keys) |k| try text.appendSlice(arena, try b.fmt("{s}\n", .{std.mem.trim(u8, k, " \t")}));
            try b.file(if (ssh.authorized_keys.len == 1) "Write the user's authorized_keys" else try b.fmt("Write the user's authorized_keys ({d} keys)", .{ssh.authorized_keys.len}), ak, text.items, 0o600);
        }
        if (ssh.generate_key) {
            const key = try b.fmt("{s}/id_ed25519", .{dir});
            try b.cmd("Generate an ed25519 key pair for the user (the fingerprint is shown)", &.{ "ssh-keygen", "-t", "ed25519", "-N", "", "-C", try b.fmt("{s}@{s}", .{ a.user, a.hostname }), "-f", key });
            if (given) {
                try b.cmd("Authorize the generated key too", &.{ "sh", "-c", "cat \"$1\" >> \"$2\"", "sh", try b.fmt("{s}.pub", .{key}), ak });
            } else {
                try b.cmd("Authorize the generated key", &.{ "cp", try b.fmt("{s}.pub", .{key}), ak });
                try b.cmd("Restrict authorized_keys", &.{ "chmod", "600", ak });
            }
            if (ssh.key_backup) |to| {
                try b.cmd(try b.fmt("Back up the generated key pair to {s} (if this fails, the pair is still in /home/{s}/.ssh/ on the new system)", .{ to, a.user }), &.{
                    "sh", "-c", key_backup_script, "sh", to, key, try b.fmt("{s}@{s}-id_ed25519", .{ a.user, a.hostname }), probe_mod.key_auto_root,
                });
                b.softenLast();
            }
        }
        try b.cmd("Give the .ssh directory to the user", &.{ "chroot", target, "chown", "-R", try b.fmt("{s}:", .{a.user}), try b.fmt("/home/{s}/.ssh", .{a.user}) });
    }
}

/// Copies the generated pair ($2, $2.pub) into the folder $1 as $3 and $3.pub, or $3-2... when such a file is
/// there already (nothing is written over). A stick mounted read-only (the live initramfs mounts the one a
/// Ventoy-booted .iso is on so, and the installer mounts media read-only) is remounted read-write for the copy and
/// read-only again after; one the installer mounted under $4 is unmounted. chmod fails on FAT and NTFS, which
/// have no modes: that is not an error.
const key_backup_script =
    \\d=$1 k=$2 base=$3 ours=$4
    \\[ -d "$d" ] || { echo "$d is not a folder (is the stick still plugged in?)" >&2; exit 1; }
    \\mp=$(df -P "$d" | awk 'NR == 2 { print $6 }')
    \\[ -n "$mp" ] || { echo "can't tell what $d is mounted on" >&2; exit 1; }
    \\ro=0
    \\if awk -v m="$mp" '$2 == m && $4 ~ /(^|,)ro(,|$)/ { f = 1 } END { exit !f }' /proc/mounts; then
    \\    mount -o remount,rw "$mp" || { echo "$mp can't be made writable" >&2; exit 1; }
    \\    ro=1
    \\fi
    \\n=$base i=1
    \\while [ -e "$d/$n" ] || [ -e "$d/$n.pub" ]; do i=$((i + 1)); n=$base-$i; done
    \\r=0
    \\if cp "$k" "$d/$n" && cp "$k.pub" "$d/$n.pub"; then
    \\    chmod 600 "$d/$n" 2>/dev/null || true
    \\    echo "the key pair is saved as $d/$n and $d/$n.pub"
    \\else
    \\    r=1
    \\fi
    \\sync
    \\[ "$ro" = 1 ] && mount -o remount,ro "$mp"
    \\case $mp in "$ours"/*) umount "$mp" && rmdir "$mp" ;; esac
    \\exit $r
;

/// The ESP size of the automatic layout for this disk (`probe.autoEspMiB`): the layouts with a /boot partition
/// need 2 GiB more.
pub fn autoEsp(p: Probe, a: Answers, disk: Disk) u64 {
    const snapshots = snapshotLayout(p, a.partitioning, a.bootloader, a.root_fs);
    const separate_boot = a.root_fs == .zfs or a.encrypt_passphrase != null or snapshots or makesBoot(.auto, a.bootloader, a.root_fs);
    return probe_mod.autoEspMiB(disk.size, p.rootfs_size, separate_boot);
}

/// A guard on the kernel choice: without ZFS, zfs is removed from the new system, and with it a ZFS kernel's modules.
/// Returns the image of a kernel that is not built for ZFS when `kernel` is one and the system does not use ZFS.
fn zfsKernelWithoutZfs(kernels: []const probe_mod.Kernel, kernel: []const u8, uses_zfs: bool) ?[]const u8 {
    if (uses_zfs) return null;
    const k = probe_mod.kernelByImage(kernels, kernel) orelse return null;
    if (!k.zfs) return null;
    for (kernels) |o| if (!o.zfs) return o.image;
    return null;
}

fn sanitize(arena: Allocator, name: []const u8) ![]u8 {
    const out = try arena.dupe(u8, name);
    for (out) |*c| if (!std.ascii.isAlphanumeric(c.*) and c.* != '-' and c.* != '_' and c.* != '.') {
        c.* = '_';
    };
    return out;
}

fn uuidFor(b: *Builder, ids: files.Ids, name: []const u8) ![]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(ids.root_fs_uuid);
    h.update(name);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return files.uuidFromBytes(b.arena, digest[0..16]);
}

/// A NetworkManager keyfile for one wired interface.
fn nmEthernet(b: *Builder, ids: files.Ids, ifc: answers_mod.Iface, net: answers_mod.Network) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(b.arena, try b.fmt("[connection]\nid=dk-{s}\nuuid={s}\ntype=ethernet\ninterface-name={s}\n", .{ ifc.name, try uuidFor(b, ids, ifc.name), ifc.name }));
    if (ifc.kind == .disabled) try o.appendSlice(b.arena, "autoconnect=false\n");
    try o.appendSlice(b.arena, "\n[ethernet]\n");
    const addr = ifc.address;
    for ([_]bool{ false, true }) |six| {
        try o.appendSlice(b.arena, if (six) "\n[ipv6]\n" else "\n[ipv4]\n");
        var has_dns = false;
        for (net.dns) |d| has_dns = has_dns or answers_mod.isV6(d) == six;
        var off = ifc.kind == .disabled;
        switch (ifc.kind) {
            .disabled => try o.appendSlice(b.arena, if (six) "method=ignore\n" else "method=disabled\n"),
            .dhcp => try o.appendSlice(b.arena, "method=auto\n"),
            .static => {
                if (addr != null and answers_mod.isV6(addr.?) == six) {
                    try o.appendSlice(b.arena, try b.fmt("method=manual\naddress1={s}{s}{s}\n", .{ addr.?, if (ifc.gateway != null) "," else "", ifc.gateway orelse "" }));
                } else if (six or has_dns) {
                    // A DNS server of the other family needs that family on.
                    try o.appendSlice(b.arena, "method=auto\n");
                } else {
                    try o.appendSlice(b.arena, "method=disabled\n");
                    off = true;
                }
            },
        }
        // NetworkManager takes no DNS settings in a section that is off.
        if (!off) try o.appendSlice(b.arena, try dnsLines(b.arena, net.dns, net.search, six));
    }
    return o.items;
}

fn nmWifi(b: *Builder, ids: files.Ids, wf: answers_mod.Wifi, net: answers_mod.Network) ![]u8 {
    return wifiKeyfile(b.arena, wf.ssid, try uuidFor(b, ids, wf.ssid), wf, net.dns, net.search);
}

/// The `dns=` and `dns-search=` lines of one address family's section.
fn dnsLines(arena: Allocator, dns: []const []const u8, search: ?[]const u8, six: bool) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var any = false;
    for (dns) |d| if (answers_mod.isV6(d) == six) {
        if (!any) try o.appendSlice(arena, "dns=");
        any = true;
        try o.appendSlice(arena, d);
        try o.append(arena, ';');
    };
    if (any) try o.append(arena, '\n');
    if (search) |s| try o.appendSlice(arena, try std.fmt.allocPrint(arena, "dns-search={s};\n", .{s}));
    return o.items;
}

/// A string value in a keyfile: a leading space, which reading would drop, is written `\s`.
/// (The validators keep backslashes, quotes and control characters out.)
fn keyfileText(arena: Allocator, s: []const u8) ![]const u8 {
    var n: usize = 0;
    while (n < s.len and s[n] == ' ') n += 1;
    var o: std.ArrayList(u8) = .empty;
    for (0..n) |_| try o.appendSlice(arena, "\\s");
    try o.appendSlice(arena, s[n..]);
    return o.items;
}

/// An SSID value. NetworkManager reads `12;34;` as a list of bytes, so a name that looks
/// like one is written as the list of its own bytes.
fn keyfileSsid(arena: Allocator, s: []const u8) ![]const u8 {
    const looks_like_bytes = s.len > 0 and s[s.len - 1] == ';' and std.ascii.isDigit(s[0]) and std.mem.indexOfNone(u8, s, "0123456789;") == null;
    if (!looks_like_bytes) return keyfileText(arena, s);
    var o: std.ArrayList(u8) = .empty;
    for (s) |c| try o.appendSlice(arena, try std.fmt.allocPrint(arena, "{d};", .{c}));
    return o.items;
}

/// A NetworkManager keyfile for a WPA network.
pub fn wifiKeyfile(arena: Allocator, id: []const u8, uuid: []const u8, wf: answers_mod.Wifi, dns: []const []const u8, search: ?[]const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\[connection]
        \\id={s}
        \\uuid={s}
        \\type=wifi
        \\
        \\[wifi]
        \\mode=infrastructure
        \\ssid={s}
        \\{s}
        \\[wifi-security]
        \\key-mgmt=wpa-psk
        \\psk={s}
        \\
        \\[ipv4]
        \\method=auto
        \\{s}
        \\[ipv6]
        \\method=auto
        \\{s}
    , .{ try keyfileText(arena, id), uuid, try keyfileSsid(arena, wf.ssid), if (wf.hidden) "hidden=true\n" else "", try keyfileText(arena, wf.psk), try dnsLines(arena, dns, search, false), try dnsLines(arena, dns, search, true) });
}

/// For dhcpcd, DNS and the search domain live in interface blocks, so with WiFi each wireless
/// interface without settings of its own gets one.
fn withWifiIfaces(b: *Builder, p: Probe, net: answers_mod.Network) !answers_mod.Network {
    if (net.wifi == null or (net.dns.len == 0 and net.search == null)) return net;
    var list: std.ArrayList(answers_mod.Iface) = .empty;
    try list.appendSlice(b.arena, net.ifaces);
    next: for (p.net_ifaces) |w| {
        if (!w.wireless) continue;
        for (net.ifaces) |have| if (std.mem.eql(u8, have.name, w.name)) continue :next;
        try list.append(b.arena, .{ .name = w.name, .kind = .dhcp });
    }
    var out = net;
    out.ifaces = list.items;
    return out;
}

/// dhcpcd.conf lines for the interfaces (static, disabled) and DNS.
fn dhcpcdConf(b: *Builder, net: answers_mod.Network) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(b.arena, "\n# Added by the installer.\n");
    for (net.ifaces) |ifc| {
        switch (ifc.kind) {
            .dhcp => {
                if (net.dns.len == 0 and net.search == null) continue;
                try o.appendSlice(b.arena, try b.fmt("interface {s}\n", .{ifc.name}));
            },
            .disabled => try o.appendSlice(b.arena, try b.fmt("interface {s}\nnoipv4\nnoipv6\n", .{ifc.name})),
            .static => {
                const a = ifc.address.?;
                try o.appendSlice(b.arena, try b.fmt("interface {s}\n", .{ifc.name}));
                if (answers_mod.isV6(a)) {
                    try o.appendSlice(b.arena, try b.fmt("static ip6_address={s}\n", .{a}));
                    if (ifc.gateway) |g| try o.appendSlice(b.arena, try b.fmt("# gateway {s} comes from router advertisements; set it by hand if needed\n", .{g}));
                } else {
                    try o.appendSlice(b.arena, try b.fmt("static ip_address={s}\n", .{a}));
                    if (ifc.gateway) |g| try o.appendSlice(b.arena, try b.fmt("static routers={s}\n", .{g}));
                }
            },
        }
        if (ifc.kind != .disabled) {
            if (net.dns.len > 0) try o.appendSlice(b.arena, try b.fmt("static domain_name_servers={s}\n", .{try std.mem.join(b.arena, " ", net.dns)}));
            if (net.search) |sd| try o.appendSlice(b.arena, try b.fmt("static domain_search={s}\n", .{sd}));
        }
    }
    return o.items;
}

/// `sh -c` script that appends standard input to the file `$1` and prints nothing.
pub const append_private = "umask 077 && cat >> \"$1\"";

/// Network configuration (the network screens). The stack present in the
/// image decides the file format: NetworkManager keyfiles, or dhcpcd.conf and
/// wpa_supplicant.conf. Nothing is written for "as the image has it".
fn planNetwork(b: *Builder, p: Probe, a: Answers, ids: files.Ids) BuildError!void {
    const net = a.network orelse return;
    const arena = b.arena;
    switch (net.mode) {
        .manual => {
            try b.steps.append(arena, .{ .desc = "Network: left unconfigured; the network services are disabled (set it up after the first boot)", .action = .note });
            return;
        },
        .@"manual-shell" => {
            try b.steps.append(arena, .{ .desc = "Network: configure by hand now", .action = .shell });
            return;
        },
        else => {},
    }
    if (p.net_stack == .none) return b.refuse("the image has no network stack (NetworkManager or dhcpcd) to configure", .{});
    const conns = target ++ "/etc/NetworkManager/system-connections";
    if (net.mode == .copy) {
        if (p.net_stack != .networkmanager) return b.refuse("copying the live connection needs NetworkManager in the image", .{});
        const name = net.copy orelse return b.refuse("no connection chosen to copy", .{});
        var found = false;
        for (p.live_connections) |c| if (std.mem.eql(u8, c, name)) {
            found = true;
        };
        if (!found) return b.refuse("the live system has no NetworkManager connection {s}", .{name});
        try b.cmd("Create the NetworkManager connections directory", &.{ "mkdir", "-p", "-m", "700", conns });
        try b.cmd("Copy the live session's network connection", &.{ "cp", "-p", try b.fmt("{s}/{s}", .{ probe_mod.nm_connections_dir, name }), conns ++ "/" });
        return;
    }
    for (net.ifaces) |ifc| {
        if (ifc.kind == .static and (ifc.address == null)) return b.refuse("static interface {s} has no address", .{ifc.name});
    }
    if (net.dns.len > 0 and net.ifaces.len == 0 and net.wifi == null) return b.refuse("DNS servers need an interface to apply to", .{});
    switch (p.net_stack) {
        .networkmanager => {
            var made = false;
            for (net.ifaces) |ifc| {
                if (ifc.kind == .dhcp and net.dns.len == 0 and net.search == null) continue;
                if (!made) try b.cmd("Create the NetworkManager connections directory", &.{ "mkdir", "-p", "-m", "700", conns });
                made = true;
                try b.file(try b.fmt("NetworkManager connection for {s} ({s})", .{ ifc.name, @tagName(ifc.kind) }), try b.fmt("{s}/dk-{s}.nmconnection", .{ conns, ifc.name }), try nmEthernet(b, ids, ifc, net), 0o600);
            }
            if (net.wifi) |wf| {
                if (!made) try b.cmd("Create the NetworkManager connections directory", &.{ "mkdir", "-p", "-m", "700", conns });
                try b.steps.append(arena, .{ .desc = try b.fmt("NetworkManager WiFi connection for {s}", .{wf.ssid}), .action = .{ .write_file = .{
                    .path = try b.fmt("{s}/wifi-{s}.nmconnection", .{ conns, try sanitize(arena, wf.ssid) }),
                    .contents = try nmWifi(b, ids, wf, net),
                    .mode = 0o600,
                    .secret = true,
                } } });
            }
        },
        .dhcpcd => {
            const conf = try dhcpcdConf(b, try withWifiIfaces(b, p, net));
            if (std.mem.indexOf(u8, conf, "interface ") != null) {
                try b.cmdStdin("Append the interface settings to dhcpcd.conf", &.{ "tee", "-a", target ++ "/etc/dhcpcd.conf" }, conf, false);
            }
            if (net.wifi) |wf| {
                const wconf = try b.fmt("\nnetwork={{\n    ssid=\"{s}\"\n    psk=\"{s}\"\n{s}}}\n", .{ wf.ssid, wf.psk, if (wf.hidden) "    scan_ssid=1\n" else "" });
                try b.cmd("Create /etc/wpa_supplicant", &.{ "mkdir", "-p", target ++ "/etc/wpa_supplicant" });
                // Not `tee`: it copies its input to its output, which is logged and shown. The umask keeps a
                // new file private from the moment it exists.
                try b.cmdStdin("Add the WiFi network to wpa_supplicant.conf (passphrase hidden)", &.{ "sh", "-c", append_private, "sh", target ++ "/etc/wpa_supplicant/wpa_supplicant.conf" }, wconf, true);
                try b.cmd("Restrict wpa_supplicant.conf", &.{ "chmod", "600", target ++ "/etc/wpa_supplicant/wpa_supplicant.conf" });
            }
        },
        .none => unreachable,
    }
}

/// Extra packages from the repository medium: `apk --root` with only that
/// repository, offline. Failure is a warning (the base system is complete).
fn planRepoPackages(b: *Builder, p: Probe, a: Answers, kernel: []const u8) BuildError!void {
    if (a.packages.len == 0 and !a.upgrade) {
        // Nothing to install, but a medium the screens mounted is still to be let go.
        if (p.repo) |r| if (r.mounted_dev != null) try unmountRepo(b, r.root);
        return;
    }
    for (a.packages) |name| {
        if (!answers_mod.validPackageName(name)) return b.refuse("invalid package name: {s}", .{name});
    }
    const arena = b.arena;
    var argv: std.ArrayList([]const u8) = .empty;
    var from: []const u8 = undefined;
    var repo_kept: ?probe_mod.Repo = null;
    if (a.online) {
        // The live system's own repositories and keys, over the network.
        try argv.appendSlice(arena, &.{ "apk", "--root", target, "--no-progress", "--no-cache", "--repositories-file", "/etc/apk/repositories", "--keys-dir", "/etc/apk/keys" });
        from = "the live system's repositories (online)";
    } else {
        const repo = p.repo orelse return b.refuse("packages were chosen but no repository medium was found (--repo PATH, or mount one at /mnt/cdrom), and [packages] online is not set", .{});
        if (repo.keys.len > 0 and !repo.keys_trusted and !a.trust_medium_key) {
            return b.refuse("the repository's signing key ({s}) is not one the system already trusts, so the medium only vouches for itself; set [packages] trust_medium_key = true to use it anyway", .{repo.keys[0]});
        }
        const keys_dir = target ++ "/etc/apk/keys";
        // The new system goes on trusting the key only if the repository is kept.
        if (repo.keys.len > 0 and a.keep_repo) {
            try b.cmd("Create the apk key directory", &.{ "mkdir", "-p", keys_dir });
            var cp: std.ArrayList([]const u8) = .empty;
            try cp.append(arena, "cp");
            try cp.appendSlice(arena, repo.keys);
            try cp.append(arena, keys_dir);
            try b.cmd("Trust the repository's signing key", cp.items);
        }
        try argv.appendSlice(arena, &.{ "apk", "--root", target, "--no-network", "--no-progress", "--repositories-file", "/dev/null", "--repository", try repo.apkArg(arena) });
        if (repo.key_dir) |kd| try argv.appendSlice(arena, &.{ "--keys-dir", kd });
        from = repo.root;
        repo_kept = repo;
    }
    // A medium the screens mounted but the install doesn't use is still to be let go.
    if (a.online) if (p.repo) |r| if (r.mounted_dev != null) try unmountRepo(b, r.root);
    const base = argv.items;
    if (a.upgrade) {
        try b.steps.append(arena, .{
            .desc = try b.fmt("Upgrade the installed system from {s}", .{from}),
            .action = .{ .command = .{ .argv = try std.mem.concat(arena, []const u8, &.{ base, &.{"upgrade"} }) } },
            .soft = true,
        });
        // The boot loader and the initramfs are planned for the kernel the image shipped. If the upgrade
        // brought another, the old names point at it: a copy of the image and a link for the modules.
        try b.steps.append(arena, .{
            .desc = "Keep the kernel's file names the boot loader is set up with, if the upgrade changed the kernel",
            .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{ "sh", "-c", keep_kernel_name, "sh", target, kernel["vmlinuz-".len..] }) } },
            .soft = true,
        });
    }
    if (a.packages.len > 0) {
        try b.steps.append(arena, .{
            .desc = try b.fmt("Install {d} extra package(s) from {s}", .{ a.packages.len, from }),
            .action = .{ .command = .{ .argv = try std.mem.concat(arena, []const u8, &.{ base, &.{"add"}, a.packages }) } },
            .soft = true,
        });
    }
    if (repo_kept) |repo| {
        if (a.keep_repo) {
            const rel = if (repo.rel_dir.len > 0) repo.rel_dir else try b.fmt("apks/{s}", .{probe_mod.repoArch()});
            const line = try b.fmt(
                \\
                \\# The installation medium's repository, kept by the installer. Mount the
                \\# disc or stick at /mnt/cdrom, remove the "#" and run `apk update` to use it.
                \\#/mnt/cdrom/{s}{s}
                \\
            , .{ rel, if (std.mem.eql(u8, repo.index, "Packages.adb")) "/Packages.adb" else "" });
            try b.cmdStdin("Keep the repository (commented out) in the new system", &.{ "tee", "-a", target ++ "/etc/apk/repositories" }, line, false);
        }
        if (repo.mounted_dev) |_| try unmountRepo(b, repo.root);
    }
}

/// $1 the target, $2 the kernel version the plan was made for.
const keep_kernel_name =
    \\t=$1; v=$2
    \\[ -e "$t/boot/vmlinuz-$v" ] && exit 0
    \\new=$(ls -1 "$t"/boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1)
    \\[ -n "$new" ] || exit 1
    \\nv=${new##*/vmlinuz-}
    \\cp "$new" "$t/boot/vmlinuz-$v" || exit 1
    \\[ -e "$t/lib/modules/$v" ] || { [ -d "$t/lib/modules/$nv" ] && ln -s "$nv" "$t/lib/modules/$v"; }
    \\exit 0
;

fn unmountRepo(b: *Builder, root: []const u8) !void {
    // Soft: a busy medium must not stop the install short of its boot loader.
    try b.steps.append(b.arena, .{
        .desc = "Unmount the repository medium",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "umount", root }) } },
        .soft = true,
    });
}

fn espBootx64(_: Probe, disk: Disk, esp_dev: []const u8) bool {
    const part = disk.findPartition(esp_dev) orelse return true;
    return part.has_bootx64 orelse true;
}

/// udev removes and re-adds the partition nodes while the kernel re-reads a
/// new table; formatting straight after `sfdisk` can find /dev/vda2 missing
/// (seen in QEMU on the dkde image). Wait for udev when it is there.
/// The automatic layout with the root encrypted (LUKS2): BIOS boot, ESP, an unencrypted /boot, and the root.
/// The passphrase goes to cryptsetup on stdin, without a newline (as the boot prompt reads it), and is never logged.
fn planAutoEncrypted(b: *Builder, disk: Disk, root_fs: fs_mod.Fs, ids: files.Ids, passphrase: []const u8, esp_mib: u64) BuildError!Layout {
    const arena = b.arena;
    const esp_dev = try files.partitionPath(arena, disk.name, 2);
    const boot_dev = try files.partitionPath(arena, disk.name, 3);
    const luks_dev = try files.partitionPath(arena, disk.name, 4);
    const luks_uuid = try extraUuid(arena, ids, "luks");
    const boot_uuid = try extraUuid(arena, ids, boot_dev);
    const name = try b.fmt("luks-{s}", .{luks_uuid});
    const mapper = try b.fmt("/dev/mapper/{s}", .{name});
    try b.cmd("Erase all signatures on the disk", &.{ "wipefs", "-a", disk.path });
    try b.cmdStdin("Write the partition table", &.{ "sfdisk", "--wipe-partitions", "always", disk.path }, try files.sfdiskScriptWithBoot(arena, ids, esp_mib, try extraUuid(arena, ids, "boot-partition"), files.guid_linux), false);
    try waitForDevices(b);
    try b.cmd("Format the EFI System Partition", &.{ "mkfs.vfat", "-F", "32", "-i", ids.esp_vol_id, esp_dev });
    try b.cmd("Format /boot (ext4, not encrypted)", try fs_mod.mkfsArgv(arena, .ext4, null, boot_uuid, boot_dev, true, false));
    try b.cmdStdin("Encrypt the root partition (LUKS2)", &.{ "cryptsetup", "luksFormat", "--type", "luks2", "--batch-mode", "--uuid", luks_uuid, "--key-file", "-", luks_dev }, passphrase, true);
    try b.cmdStdin("Open the encrypted root", &.{ "cryptsetup", "open", "--key-file", "-", luks_dev, name }, passphrase, true);
    try b.cmd(try b.fmt("Format the root filesystem ({s})", .{fs_mod.info(root_fs).name}), try fs_mod.mkfsArgv(arena, root_fs, null, ids.root_fs_uuid, mapper, true, false));
    return .{
        .root_dev = mapper,
        .root_partuuid = ids.root_partuuid,
        .root_uuid = ids.root_fs_uuid,
        .esp_dev = esp_dev,
        .esp_uuid = try files.volIdToUuid(arena, ids.esp_vol_id),
        .esp_fresh = true,
        .luks = .{ .dev = luks_dev, .uuid = luks_uuid, .name = name, .passphrase = passphrase },
        .extra = try bootMount(arena, boot_dev, boot_uuid, 3),
    };
}

/// The subvolumes of the snapshot layout, and `layout.extra` with their mounts added, parents first. One that a
/// drive is mounted over is not made.
fn planSubvolumes(b: *Builder, layout: Layout, drives: []const mounts_mod.Mount) BuildError![]const PlannedMount {
    const arena = b.arena;
    const top = "/run/dkrescue-install/btrfs-top";
    try b.cmd("Create a directory for the filesystem's top level", &.{ "mkdir", "-p", top });
    try b.cmd("Mount the top level of the root filesystem", &.{ "mount", layout.root_dev, top });
    try b.cmd("Create the root subvolume", &.{ "btrfs", "subvolume", "create", top ++ "/@" });
    var out: std.ArrayList(PlannedMount) = .empty;
    try out.appendSlice(arena, layout.extra);
    for (separate) |part| {
        var covered = false;
        for (drives) |m| if (std.mem.eql(u8, part.at, m.at)) {
            covered = true;
        };
        if (covered) continue;
        try b.cmd(try b.fmt("Create the subvolume for {s}", .{part.at}), &.{ "btrfs", "subvolume", "create", try b.fmt("{s}/{s}", .{ top, part.subvolume }) });
        const subvol = try b.fmt("subvol={s}", .{part.subvolume});
        try out.append(arena, .{
            .mount = .{ .dev = layout.root_dev, .at = part.at, .options = subvol },
            .fstab = .{ .uuid = layout.root_uuid, .at = part.at, .fstype = "btrfs", .options = try b.fmt("defaults,noatime,{s}", .{subvol}), .pass = 0 },
            .asked_options = null,
            .format = null,
            .number = null,
        });
    }
    try b.cmd("Unmount the top level", &.{ "umount", top });
    std.mem.sort(PlannedMount, out.items, {}, mountsBefore);
    return out.items;
}

fn mountsBefore(_: void, x: PlannedMount, y: PlannedMount) bool {
    return std.mem.lessThan(u8, x.mount.at, y.mount.at);
}

/// The automatic layout with a separate ext4 /boot, which a rollback of the root leaves alone.
fn planAutoBoot(b: *Builder, disk: Disk, root_fs: fs_mod.Fs, ids: files.Ids, esp_mib: u64) BuildError!Layout {
    const arena = b.arena;
    const esp_dev = try files.partitionPath(arena, disk.name, 2);
    const boot_dev = try files.partitionPath(arena, disk.name, 3);
    const root_dev = try files.partitionPath(arena, disk.name, 4);
    const boot_uuid = try extraUuid(arena, ids, boot_dev);
    try b.cmd("Erase all signatures on the disk", &.{ "wipefs", "-a", disk.path });
    try b.cmdStdin("Write the partition table", &.{ "sfdisk", "--wipe-partitions", "always", disk.path }, try files.sfdiskScriptWithBoot(arena, ids, esp_mib, try extraUuid(arena, ids, "boot-partition"), files.guid_linux), false);
    try waitForDevices(b);
    try b.cmd("Format the EFI System Partition", &.{ "mkfs.vfat", "-F", "32", "-i", ids.esp_vol_id, esp_dev });
    try b.cmd("Format /boot (ext4)", try fs_mod.mkfsArgv(arena, .ext4, null, boot_uuid, boot_dev, true, false));
    try b.cmd(try b.fmt("Format the root filesystem ({s})", .{fs_mod.info(root_fs).name}), try fs_mod.mkfsArgv(arena, root_fs, null, ids.root_fs_uuid, root_dev, true, false));
    return .{
        .root_dev = root_dev,
        .root_partuuid = ids.root_partuuid,
        .root_uuid = ids.root_fs_uuid,
        .esp_dev = esp_dev,
        .esp_uuid = try files.volIdToUuid(arena, ids.esp_vol_id),
        .esp_fresh = true,
        .extra = try bootMount(arena, boot_dev, boot_uuid, 3),
    };
}

/// Whether the new system has a use for ZFS: its root, the zfs service or packages asked for, or a pool already on
/// a partition that the install leaves alone.
fn usesZfs(p: Probe, a: Answers, target_disk: Disk) bool {
    if (a.root_fs == .zfs or hasName(a.services_enable, "zfs")) return true;
    for (a.packages) |n| if (std.mem.startsWith(u8, n, "zfs")) return true;
    for (p.disks) |d| {
        if (a.partitioning == .auto and std.mem.eql(u8, d.path, target_disk.path)) continue;
        for (d.partitions) |q| if (q.fstype) |t| if (std.mem.eql(u8, t, "zfs_member")) return true;
        if (d.fstype) |t| if (std.mem.eql(u8, t, "zfs_member")) return true;
    }
    return false;
}

/// The boot loader packages the new system has no use for. efibootmgr is not one: it stays.
fn unusedLoaders(loader: bl_mod.Bootloader, firmware: probe_mod.Firmware) []const []const u8 {
    return switch (loader) {
        .dklilo => &.{ "grub", "grub-i386-pc", "grub-x86_64-efi", "systemd-boot" },
        .grub => if (firmware == .uefi) &.{ "dklilo", "grub-i386-pc", "systemd-boot" } else &.{ "dklilo", "grub-x86_64-efi", "systemd-boot" },
        .@"systemd-boot" => &.{ "dklilo", "grub", "grub-i386-pc", "grub-x86_64-efi" },
    };
}

/// $1 the target, then packages to remove. Offline. rescue-tools is a bundle and dkinstaller has dependencies the
/// system needs (openssh, sudo, the SELinux tools): what they pulled in is kept by name first, or it would all go.
const remove_unused =
    \\r=$1
    \\shift
    \\a() { apk --no-network --no-progress --repositories-file /dev/null --root "$r" "$@"; }
    \\# A failing apk must not look like "nothing to remove".
    \\a info -e apk-tools > /dev/null || exit 1
    \\gone=" $* "
    \\have=
    \\keep=
    \\for p in "$@"; do
    \\    a info -e "$p" > /dev/null 2>&1 || continue
    \\    have="$have $p"
    \\    case $p in
    \\    rescue-tools | dkinstaller)
    \\        deps=$(a info -q -R "$p") || exit 1
    \\        for d in $deps; do
    \\            case $gone in *" $d "*) ;; *) keep="$keep $d" ;; esac
    \\        done
    \\        ;;
    \\    esac
    \\done
    \\[ -n "$have" ] || exit 0
    \\if [ -n "$keep" ]; then a add $keep || exit 1; fi
    \\a del $have
;

/// $1 the target. Offline: only removes. A boot.d link left behind would stop dinit at boot.
const remove_zfs =
    \\apk --no-network --no-progress --repositories-file /dev/null --root "$1" del zfs zfs-initramfs || exit 1
    \\[ -e "$1/usr/sbin/zpool" ] && exit 1
    \\rm -f "$1/etc/dinit.d/boot.d/zfs" "$1/etc/dinit.d/boot.d/zed"
;

/// The ext4 /boot the installer makes, partition `number` of the target disk.
fn bootMount(arena: Allocator, dev: []const u8, uuid: []const u8, number: u32) ![]const PlannedMount {
    const ext4 = fs_mod.info(.ext4);
    return arena.dupe(PlannedMount, &.{.{
        .mount = .{ .dev = dev, .at = "/boot", .fat = false, .kept = false, .options = null },
        .fstab = .{ .uuid = uuid, .at = "/boot", .fstype = ext4.fstab_type, .options = ext4.fstab_options, .pass = 2 },
        .asked_options = null,
        .format = null,
        .number = number,
    }});
}

/// The ZFS module, loaded before anything is changed.
fn loadZfs(b: *Builder) !void {
    try b.cmd("Load the ZFS module", &.{ "modprobe", "zfs" });
}

/// The pool of a ZFS root on the partition with this PARTUUID, and its root dataset. The pool is made with the
/// target as its altroot, so its datasets mount under it and no cache file is written.
fn makeZfsPool(b: *Builder, partuuid: []const u8) !void {
    // A name that stays the same when disks are renumbered.
    const pool_dev = try b.fmt("/dev/disk/by-partuuid/{s}", .{partuuid});
    try b.cmd("Create the mount point for the pool", &.{ "mkdir", "-p", target });
    // -f: the partition may still carry an old pool's labels.
    try b.cmd("Create the ZFS pool", &.{ "zpool", "create", "-f", "-o", "ashift=12", "-O", "compression=lz4", "-O", "acltype=posixacl", "-O", "xattr=sa", "-O", "relatime=on", "-O", "mountpoint=none", "-R", target, zfs_pool, pool_dev });
    try b.cmd("Create the dataset for system roots", &.{ "zfs", "create", "-o", "mountpoint=none", zfs_pool ++ "/ROOT" });
    try b.cmd("Create the root dataset", &.{ "zfs", "create", "-o", "mountpoint=/", "-o", "canmount=noauto", zfs_root });
}

/// The automatic layout with a ZFS root: BIOS boot, ESP, an ext4 /boot, and the pool.
fn planAutoZfs(b: *Builder, disk: Disk, ids: files.Ids, esp_mib: u64) BuildError!Layout {
    const arena = b.arena;
    const esp_dev = try files.partitionPath(arena, disk.name, 2);
    const boot_dev = try files.partitionPath(arena, disk.name, 3);
    const boot_uuid = try extraUuid(arena, ids, boot_dev);
    try loadZfs(b);
    try b.cmd("Erase all signatures on the disk", &.{ "wipefs", "-a", disk.path });
    try b.cmdStdin("Write the partition table", &.{ "sfdisk", "--wipe-partitions", "always", disk.path }, try files.sfdiskScriptWithBoot(arena, ids, esp_mib, try extraUuid(arena, ids, "boot-partition"), files.guid_zfs), false);
    try waitForDevices(b);
    try b.cmd("Format the EFI System Partition", &.{ "mkfs.vfat", "-F", "32", "-i", ids.esp_vol_id, esp_dev });
    try b.cmd("Format /boot (ext4)", try fs_mod.mkfsArgv(arena, .ext4, null, boot_uuid, boot_dev, true, false));
    try makeZfsPool(b, ids.root_partuuid);
    return .{
        .root_dev = zfs_root,
        .root_partuuid = ids.root_partuuid,
        .root_uuid = ids.root_fs_uuid,
        .esp_dev = esp_dev,
        .esp_uuid = try files.volIdToUuid(arena, ids.esp_vol_id),
        .esp_fresh = true,
        .zfs = true,
        .extra = try bootMount(arena, boot_dev, boot_uuid, 3),
    };
}

fn waitForDevices(b: *Builder) !void {
    const paths = [_][]const u8{ "/usr/sbin/udevadm", "/sbin/udevadm", "/usr/bin/udevadm", "/bin/udevadm" };
    try b.steps.append(b.arena, .{
        .desc = "Wait for the new partition devices to settle",
        .action = .{ .command = .{ .argv = try b.arena.dupe([]const u8, &.{ "udevadm", "settle", "--timeout=30" }) } },
        .when = .{ .any_of = &paths },
        .soft = true,
    });
}

fn planAuto(b: *Builder, disk: Disk, root_fs: fs_mod.Fs, grub_boot: bool, ids: files.Ids, esp_mib: u64) BuildError!Layout {
    const arena = b.arena;
    const esp_dev = try files.partitionPath(arena, disk.name, 2);
    const root_dev = try files.partitionPath(arena, disk.name, 3);
    try b.cmd("Erase all signatures on the disk", &.{ "wipefs", "-a", disk.path });
    try b.cmdStdin("Write the partition table", &.{ "sfdisk", "--wipe-partitions", "always", disk.path }, try files.sfdiskScript(arena, ids, esp_mib), false);
    try waitForDevices(b);
    try b.cmd("Format the EFI System Partition", &.{ "mkfs.vfat", "-F", "32", "-i", ids.esp_vol_id, esp_dev });
    // Forced: `wipefs` cleared only the disk's own signatures, so a disk used before can have an
    // old filesystem where a new partition starts, which mkfs.btrfs and mkfs.xfs refuse.
    try b.cmd(try b.fmt("Format the root filesystem ({s})", .{fs_mod.info(root_fs).name}), try fs_mod.mkfsArgv(arena, root_fs, null, ids.root_fs_uuid, root_dev, true, grub_boot));
    return .{
        .root_dev = root_dev,
        .root_partuuid = ids.root_partuuid,
        .root_uuid = ids.root_fs_uuid,
        .esp_dev = esp_dev,
        .esp_uuid = try files.volIdToUuid(arena, ids.esp_vol_id),
        .esp_fresh = true,
    };
}

/// The smallest root accepted in free space when the system's size isn't known.
const unknown_min_root: u64 = 8 * 1024 * MiB;

/// What a free-space install needs: the ESP it will share, the room, and the new partition's number.
pub const FreeSpace = struct { esp: Partition, free: probe_mod.Free, number: u32 };

pub const FreeResult = union(enum) { ok: FreeSpace, refused: []const u8 };

/// Whether `disk` can take a new system in its free space (SPEC.md 5.3.6). `esp_name` is the
/// ESP asked for, if any.
pub fn freeSpace(arena: Allocator, p: Probe, disk: Disk, esp_name: ?[]const u8) Allocator.Error!FreeResult {
    const no = struct {
        fn f(al: Allocator, comptime t: []const u8, args: anytype) Allocator.Error!FreeResult {
            return .{ .refused = try std.fmt.allocPrint(al, t, args) };
        }
    }.f;
    if (p.firmware != .uefi) return no(arena, "installing into free space is for UEFI only; for BIOS, make the partitions first and use the existing ones", .{});
    if (!std.mem.eql(u8, disk.table orelse "", "gpt")) return no(arena, "installing into free space needs a GPT partition table", .{});

    var esp: ?Partition = null;
    if (esp_name) |name| {
        const e = disk.findPartition(name) orelse return no(arena, "ESP {s} is not on {s}", .{ name, disk.path });
        if (!isEspType(e.parttype)) return no(arena, "{s} is not typed as an EFI System Partition", .{e.path});
        esp = e;
    } else {
        var found: u32 = 0;
        var with_windows: u32 = 0;
        for (disk.partitions) |q| if (isEspType(q.parttype)) {
            found += 1;
            if (q.has_windows_loader orelse false) {
                with_windows += 1;
                esp = q;
            } else if (with_windows == 0) esp = q;
        };
        if (found == 0) return no(arena, "{s} has no EFI System Partition to share", .{disk.path});
        if (found > 1 and with_windows != 1) return no(arena, "{s} has several EFI System Partitions: use the existing partitions to choose one", .{disk.path});
    }
    const e = esp.?;
    if (!std.mem.eql(u8, e.fstype orelse "", "vfat")) return no(arena, "ESP {s} does not hold FAT", .{e.path});
    if (e.uuid == null) return no(arena, "ESP {s} has no filesystem UUID", .{e.path});
    if (e.size < 100 * MiB) return no(arena, "ESP {s} is {d} MiB; at least 100 MiB is needed", .{ e.path, e.size / MiB });

    const need = if (p.rootfs_size) |rs| probe_mod.minRootSize(rs) else unknown_min_root;
    const have: u64 = if (disk.free) |fr| fr.bytes() else 0;
    if (have < need) return no(arena, "the largest unused space on {s} is {d} MiB; at least {d} MiB is needed. Shrink a partition first (for Windows: Disk Management, Shrink Volume)", .{ disk.path, have / MiB, need / MiB });

    var number: u32 = 1;
    next: while (number <= 128) : (number += 1) {
        for (disk.partitions) |q| if (q.number == number) continue :next;
        return .{ .ok = .{ .esp = e, .free = disk.free.?, .number = number } };
    }
    return no(arena, "{s} has no free partition number", .{disk.path});
}

/// The filesystem first, and the partition only once that has worked: a partition made smaller than its
/// filesystem loses what is past the new end. Any step that fails stops the install.
fn planShrink(b: *Builder, disk_path: []const u8, s: shrink_mod.Shrunk) !void {
    const dev = s.part.path;
    const size = try b.fmt("{d}", .{s.bytes});
    try b.cmd("Check that Windows is not hibernated", &.{ "ntfs-3g.probe", "--readwrite", dev });
    try b.cmd("Try the Windows shrink without changing anything", &.{ "ntfsresize", "--no-action", "--no-progress-bar", "--size", size, dev });
    try b.cmdStdin(try b.fmt("Shrink the Windows filesystem to {d} MiB (this can take a long time; do not turn the computer off)", .{s.bytes / MiB}), &.{ "ntfsresize", "--no-progress-bar", "--size", size, dev }, "y\n", false);
    // The start stays where it is: only the size is given.
    try b.cmdStdin("Shrink the Windows partition to match", &.{ "sfdisk", "--wipe", "never", "-N", try b.fmt("{d}", .{s.part.number}), disk_path }, try b.fmt(", {d}\n", .{s.sectors}), false);
    try waitForDevices(b);
    // --force: ntfsresize has just marked it for Windows to check.
    try b.cmd("Check the shrunk Windows filesystem", &.{ "ntfsresize", "--info", "--force", "--no-progress-bar", dev });
}

/// The /boot made in free space when dklilo can't read the root.
const free_boot_size: u64 = 2048 * MiB;

/// One new root partition in the largest unused space, with a /boot before it when dklilo can't read the root;
/// the ESP is shared and never formatted.
fn planFreeSpace(b: *Builder, p: Probe, disk: Disk, a: Answers, shrunk: ?shrink_mod.Shrunk, ids: files.Ids) BuildError!Layout {
    const arena = b.arena;
    if (a.root != null or !a.format_root or a.format_esp)
        return b.refuse("a free-space install chooses no partitions to use or format", .{});
    const s = switch (try freeSpace(arena, p, disk, a.esp)) {
        .ok => |x| x,
        .refused => |why| return b.refuse("{s}", .{why}),
    };
    // systemd-boot keeps the kernels on the ESP, and Windows makes its own only 100 MiB.
    if (a.bootloader == .@"systemd-boot" and s.esp.size < 256 * MiB)
        return b.refuse("ESP {s} is {d} MiB, too small for systemd-boot to share (it holds the kernels there): choose GRUB or dklilo", .{ s.esp.path, s.esp.size / MiB });
    const boot = makesBoot(a.partitioning, a.bootloader, a.root_fs);
    var number = s.number;
    var start = s.free.start;
    var sectors = s.free.sectors;
    var script: []const u8 = "";
    var boot_dev: []const u8 = "";
    if (boot) {
        const need = free_boot_size + if (p.rootfs_size) |rs| probe_mod.minRootSize(rs) else unknown_min_root;
        if (s.free.bytes() < need) return b.refuse("the largest unused space on {s} is {d} MiB; at least {d} MiB is needed, with a separate /boot", .{ disk.path, s.free.bytes() / MiB, need / MiB });
        const boot_sectors = free_boot_size / s.free.sector_size;
        boot_dev = try files.partitionPath(arena, disk.name, s.number);
        script = try b.fmt("{s} : start={d}, size={d}, type={s}, uuid={s}\n", .{ boot_dev, start, boot_sectors, files.guid_linux, try extraUuid(arena, ids, "boot-partition") });
        start += boot_sectors;
        sectors -= boot_sectors;
        number = next: {
            var n: u32 = s.number + 1;
            candidate: while (n <= 128) : (n += 1) {
                for (disk.partitions) |q| if (q.number == n) continue :candidate;
                break :next n;
            }
            return b.refuse("{s} has no two free partition numbers", .{disk.path});
        };
    }
    const root_dev = try files.partitionPath(arena, disk.name, number);
    if (a.root_fs == .zfs) try loadZfs(b);
    // Its output goes to the log: the way back if the table ever has to be restored by hand.
    try b.cmd("Record the partition table as it is", &.{ "sfdisk", "--dump", disk.path });
    if (shrunk) |w| try planShrink(b, disk.path, w);
    // sfdisk refuses a partition that overlaps one that is there. `--wipe never` keeps the
    // disk's signatures; `--wipe-partitions` clears old ones inside the new partition.
    try b.cmdStdin(
        try b.fmt("Add the {s} in the unused space ({d} MiB)", .{ if (boot) "/boot and root partitions" else "root partition", s.free.bytes() / MiB }),
        &.{ "sfdisk", "--append", "--wipe", "never", "--wipe-partitions", "always", disk.path },
        try b.fmt("{s}{s} : start={d}, size={d}, type={s}, uuid={s}\n", .{ script, root_dev, start, sectors, if (a.root_fs == .zfs) files.guid_zfs else files.guid_linux, ids.root_partuuid }),
        false,
    );
    try waitForDevices(b);
    var extra: []const PlannedMount = &.{};
    if (boot) {
        const boot_uuid = try extraUuid(arena, ids, boot_dev);
        try b.cmd("Format /boot (ext4)", try fs_mod.mkfsArgv(arena, .ext4, null, boot_uuid, boot_dev, true, false));
        extra = try bootMount(arena, boot_dev, boot_uuid, s.number);
    }
    if (a.root_fs == .zfs) {
        try makeZfsPool(b, ids.root_partuuid);
    } else try b.cmd(try b.fmt("Format the root filesystem ({s})", .{fs_mod.info(a.root_fs).name}), try fs_mod.mkfsArgv(arena, a.root_fs, null, ids.root_fs_uuid, root_dev, true, a.bootloader == .grub));
    return .{
        .extra = extra,
        .zfs = a.root_fs == .zfs,
        .root_dev = if (a.root_fs == .zfs) zfs_root else root_dev,
        .root_partuuid = ids.root_partuuid,
        .root_uuid = ids.root_fs_uuid,
        .esp_dev = s.esp.path,
        .esp_uuid = s.esp.uuid.?,
        .esp_fresh = false,
    };
}

fn planExisting(b: *Builder, p: Probe, disk: Disk, a: Answers, ids: files.Ids) BuildError!Layout {
    const arena = b.arena;
    const table = disk.table orelse return b.refuse("{s} has no partition table; use automatic partitioning or cfdisk first", .{disk.path});
    const gpt = std.mem.eql(u8, table, "gpt");

    const root = disk.findPartition(a.root.?) orelse return b.refuse("root partition {s} is not on {s}", .{ a.root.?, disk.path });
    if (p.rootfs_size) |rs| {
        const need = probe_mod.minRootSize(rs);
        if (root.size < need) return b.refuse("root partition {s} is {d} MiB; at least {d} MiB is needed", .{ root.path, root.size / MiB, need / MiB });
    }
    const root_partuuid = root.partuuid orelse return b.refuse("root partition {s} has no PARTUUID", .{root.path});

    var esp_part: ?Partition = null;
    if (a.esp) |name| {
        const e = disk.findPartition(name) orelse return b.refuse("ESP {s} is not on {s}", .{ name, disk.path });
        if (std.mem.eql(u8, e.path, root.path)) return b.refuse("root and ESP are the same partition", .{});
        esp_part = e;
    } else if (p.firmware == .uefi) {
        return b.refuse("a UEFI install needs an EFI System Partition", .{});
    }

    // BIOS on MBR: dklilo install-bios itself refuses if the gap before the
    // first partition can't hold stage 2 (SPEC.md 12.6: no read-only --check yet).

    var type_fixes: std.ArrayList(Step) = .empty;

    var esp_uuid: ?[]const u8 = null;
    var esp_dev: ?[]const u8 = null;
    var esp_fresh = false;
    if (esp_part) |e| {
        if (e.size < 100 * MiB) return b.refuse("ESP {s} is {d} MiB; at least 100 MiB is needed", .{ e.path, e.size / MiB });
        if (!isEspType(e.parttype)) {
            if (!a.set_esp_type) return b.refuse("{s} is not typed as an EFI System Partition (type {s}); set_esp_type = true fixes that", .{ e.path, e.parttype orelse "none" });
            try type_fixes.append(arena, .{
                .desc = "Set the partition type to EFI System",
                .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{
                    "sfdisk", "--part-type", disk.path, try b.fmt("{d}", .{e.number}), if (gpt) files.guid_esp else "ef",
                }) } },
            });
        }
        esp_dev = e.path;
        if (a.format_esp) {
            esp_fresh = true;
            esp_uuid = try files.volIdToUuid(arena, ids.esp_vol_id);
        } else {
            const fs = e.fstype orelse "none";
            if (!std.mem.eql(u8, fs, "vfat")) return b.refuse("ESP {s} holds {s}, not FAT; format it or pick another partition", .{ e.path, fs });
            esp_uuid = e.uuid orelse return b.refuse("ESP {s} has no filesystem UUID", .{e.path});
        }
    }

    // BIOS boot partition (GPT + BIOS firmware only).
    var bios_boot_dev: ?[]const u8 = null;
    if (p.firmware == .bios and gpt) {
        var found: ?Partition = null;
        for (disk.partitions) |q| if (isBiosBootType(q.parttype) and q.size >= MiB) {
            // A partition about to be formatted is not a BIOS boot partition, whatever its type says.
            if (std.mem.eql(u8, q.path, root.path)) continue;
            if (esp_part) |e| if (std.mem.eql(u8, q.path, e.path)) continue;
            found = q;
            bios_boot_dev = q.path;
            break;
        };
        if (found == null) {
            const name = a.bios_boot orelse return b.refuse("BIOS boot on a GPT disk needs a BIOS boot partition (1 MiB or more); none found", .{});
            const q = disk.findPartition(name) orelse return b.refuse("BIOS boot partition {s} is not on {s}", .{ name, disk.path });
            if (std.mem.eql(u8, q.path, root.path)) return b.refuse("root and the BIOS boot partition are the same partition", .{});
            bios_boot_dev = q.path;
            if (esp_part) |e| if (std.mem.eql(u8, q.path, e.path)) return b.refuse("the ESP and the BIOS boot partition are the same partition", .{});
            if (q.size < MiB) return b.refuse("BIOS boot partition {s} is smaller than 1 MiB", .{q.path});
            if (!isBiosBootType(q.parttype) and !biosBootCandidate(q)) return b.refuse("{s} can't become the BIOS boot partition: it must be at most {d} MiB with no filesystem, because its contents are overwritten", .{ q.path, bios_boot_max_size / MiB });
            if (!a.set_bios_boot_type) return b.refuse("{s} is not typed as BIOS boot (type {s}); set_bios_boot_type = true fixes that", .{ q.path, q.parttype orelse "none" });
            try type_fixes.append(arena, .{
                .desc = "Set the partition type to BIOS boot",
                .action = .{ .command = .{ .argv = try arena.dupe([]const u8, &.{
                    "sfdisk", "--part-type", disk.path, try b.fmt("{d}", .{q.number}), files.guid_bios_boot,
                }) } },
            });
        }
    }

    const extra = try planMounts(b, p, disk, a, ids, &.{ root.path, esp_dev, bios_boot_dev });

    // While nothing has been changed yet.
    for (extra) |x| if (x.mount.kept and std.mem.eql(u8, x.mount.at, "/home")) try checkKeptHome(b, p, a, x);

    var root_uuid: []const u8 = ids.root_fs_uuid;
    if (!a.format_root) {
        root_uuid = root.uuid orelse return b.refuse("root partition {s} has no filesystem UUID", .{root.path});
        try checkKeptRoot(b, p, a, root.path);
    }

    const zfs = a.root_fs == .zfs;
    if (zfs) try loadZfs(b);
    try b.steps.appendSlice(arena, type_fixes.items);
    if (type_fixes.items.len > 0) try waitForDevices(b);
    if (zfs) {
        try b.cmd("Erase all signatures on the root partition", &.{ "wipefs", "-a", root.path });
        try makeZfsPool(b, root_partuuid);
    } else if (a.format_root) try b.cmd(try b.fmt("Format the root filesystem ({s})", .{fs_mod.info(a.root_fs).name}), try fs_mod.mkfsArgv(arena, a.root_fs, null, ids.root_fs_uuid, root.path, true, a.bootloader == .grub));
    if (esp_fresh) {
        try b.cmd("Format the EFI System Partition", &.{ "mkfs.vfat", "-F", "32", "-i", ids.esp_vol_id, esp_dev.? });
    }
    for (extra) |x| try formatMount(b, x);

    return .{
        .extra = extra,
        .zfs = zfs,
        .root_dev = if (zfs) zfs_root else root.path,
        .root_partuuid = root_partuuid,
        .root_uuid = root_uuid,
        .esp_dev = esp_dev,
        .esp_uuid = esp_uuid,
        .esp_fresh = esp_fresh,
    };
}

// ---------------------------------------------------------------- tests

const test_ids: files.Ids = .{
    .root_fs_uuid = "11111111-2222-3333-4444-555555555555",
    .esp_vol_id = "ABCD1234",
    .root_partuuid = "aaaaaaaa-0000-0000-0000-000000000003",
    .esp_partuuid = "aaaaaaaa-0000-0000-0000-000000000002",
    .bios_partuuid = "aaaaaaaa-0000-0000-0000-000000000001",
};

fn loadFixture(arena: Allocator, name: []const u8) !Probe {
    const path = try std.fmt.allocPrint(arena, "tests/probes/{s}", .{name});
    const text = try Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(1 << 20));
    return probe_mod.fromFixture(arena, text);
}

fn testAnswers(disk: []const u8, part: answers_mod.Partitioning) Answers {
    return .{
        .disk = disk,
        .partitioning = part,
        .root_pw = .{ .hash = "$6$r$rootsecret" },
        .user = "dakota",
        .user_pw = .{ .hash = "$6$u$usersecret" },
        // Several tests install over the fixture that has Windows on it.
        .erase_windows = true,
        .replace_windows_boot_code = true,
    };
}

fn dryRun(arena: Allocator, plan: Plan) ![]u8 {
    var w: Io.Writer.Allocating = .init(arena);
    try plan.writeDryRun(&w.writer);
    return w.written();
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "auto layout on a blank UEFI NVMe machine" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    const r = try build(arena, p, testAnswers("nvme0n1", .auto), test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "wipefs -a /dev/nvme0n1\n"));
    try std.testing.expect(contains(out, "sfdisk --wipe-partitions always /dev/nvme0n1 <<'EOF'"));
    try std.testing.expect(contains(out, "mkfs.vfat -F 32 -i ABCD1234 /dev/nvme0n1p2"));
    try std.testing.expect(contains(out, "mkfs.ext4 -F -U 11111111-2222-3333-4444-555555555555 /dev/nvme0n1p3"));
    try std.testing.expect(contains(out, "dklilo install-uefi --yes /run/dkrescue-install/target/boot/efi\n"));
    try std.testing.expect(contains(out, "dklilo install-uefi --yes --removable /run/dkrescue-install/target/boot/efi\n"));
    try std.testing.expect(!contains(out, "install-bios"));
    try std.testing.expect(contains(out, "root = PARTUUID=aaaaaaaa-0000-0000-0000-000000000003"));
    try std.testing.expect(contains(out, "UUID=ABCD-1234  /boot/efi"));
    try std.testing.expect(contains(out, "sed -i 's| --autologin rescue | |' /run/dkrescue-install/target/etc/dinit.d/tty1"));
    try std.testing.expect(contains(out, "rm -f /run/dkrescue-install/target/etc/dinit.d/dkinstall-auto /run/dkrescue-install/target/etc/dinit.d/boot.d/dkinstall-auto"));
    // Passwords never appear.
    try std.testing.expect(!contains(out, "rootsecret"));
    try std.testing.expect(!contains(out, "usersecret"));
    // Programs recorded.
    var have_dklilo = false;
    for (r.plan.programs) |prog| if (std.mem.eql(u8, prog, "dklilo")) {
        have_dklilo = true;
    };
    try std.testing.expect(have_dklilo);
}

test "btrfs root: formatted with mkfs.btrfs, fstab says btrfs, when its tools and kernel support are there" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    p.tools = &.{"mkfs.btrfs"};
    p.kernel_builtin = &.{"BTRFS_FS"};
    var a = testAnswers("nvme0n1", .auto);
    a.root_fs = .btrfs;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "mkfs.btrfs -f -U 11111111-2222-3333-4444-555555555555 /dev/nvme0n1p3"));
    try std.testing.expect(!contains(out, "mkfs.ext4"));
    try std.testing.expect(contains(out, "btrfs  defaults,noatime    0 0"));
    var have = false;
    for (r.plan.programs) |prog| if (std.mem.eql(u8, prog, "mkfs.btrfs")) {
        have = true;
    };
    try std.testing.expect(have);
}

test "btrfs on existing partitions is forced (-f), as ext4 is (-F)" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-sata-fdisk.json");
    p.tools = &.{"mkfs.btrfs"};
    p.kernel_builtin = &.{"BTRFS_FS"};
    var a = testAnswers("sda", .existing);
    a.root_fs = .btrfs;
    a.root = "sda2";
    a.esp = "sda1";
    a.set_esp_type = true;
    const r = try build(arena, p, a, test_ids);
    switch (r) {
        .plan => |pl| try std.testing.expect(contains(try dryRun(arena, pl), "mkfs.btrfs -f")),
        .refused => |why| {
            std.debug.print("refused: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    }
}

test "a root filesystem that cannot be used is refused with the reason, before anything is written" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const base = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = testAnswers("nvme0n1", .auto);

    a.root_fs = .btrfs;
    const no_tool = try build(arena, base, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, no_tool.refused, "the live disc is missing mkfs.btrfs (package btrfs-progs)") != null);

    var with_tool = base;
    with_tool.tools = &.{"mkfs.btrfs"};
    const module = try build(arena, with_tool, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, module.refused, "needs an initramfs") != null);

    a.root_fs = .xfs;
    var xfs = base;
    xfs.tools = &.{"mkfs.xfs"};
    xfs.kernel_builtin = &.{"XFS_FS"};
    a.partitioning = .existing;
    a.root = "nvme0n1p9";
    try std.testing.expect((try build(arena, xfs, a, test_ids)) == .refused);
    a.partitioning = .auto;
    a.root = null;

    a.root_fs = .zfs;
    var zfs = base;
    zfs.tools = &.{ "zpool", "zfs" };
    const z = try build(arena, zfs, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, z.refused, "initramfs") != null);
}

test "ext2 needs mkfs.ext2 on the live disc; ext4 (the default) needs nothing extra" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const base = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = testAnswers("nvme0n1", .auto);
    a.root_fs = .ext2;
    const missing = try build(arena, base, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, missing.refused, "missing mkfs.ext2 (package e2fsprogs)") != null);
    var p = base;
    p.tools = &.{"mkfs.ext2"};
    const ok = try build(arena, p, a, test_ids);
    try std.testing.expect(contains(try dryRun(arena, ok.plan), "mkfs.ext2 -F -U "));
}

test "Windows is not destroyed unless erase_windows says so" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "bios-sata-windows.json");
    var a = testAnswers("sda", .auto);
    a.erase_windows = false;
    const no = try build(arena, p, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, no.refused, "/dev/sda2 (NTFS)") != null);
    try std.testing.expect(std.mem.indexOf(u8, no.refused, "erase_windows = true") != null);
    a.erase_windows = true;
    try std.testing.expectEqual(@as(usize, 2), (try build(arena, p, a, test_ids)).plan.windows_lost.len);

    // Existing partitions: only what gets formatted counts, the ESP only when asked to.
    var e = testAnswers("sda", .existing);
    e.root = "sda2";
    e.erase_windows = false;
    try std.testing.expectEqual(@as(usize, 1), (try windows.atRisk(arena, p, e)).len);
    e.root = "sda9";
    try std.testing.expectEqual(@as(usize, 0), (try windows.atRisk(arena, p, e)).len);
    e.mounts = &.{.{ .device = "/dev/sda1", .at = "/data", .format = true }};
    try std.testing.expectEqual(@as(usize, 1), (try windows.atRisk(arena, p, e)).len);
    e.mounts = &.{.{ .device = "/dev/sda1", .at = "/data" }};
    try std.testing.expectEqual(@as(usize, 0), (try windows.atRisk(arena, p, e)).len);
}

test "Windows that stays is listed, so its warnings are shown" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "bios-sata-windows.json");
    try std.testing.expectEqual(@as(usize, 2), (try windows.kept(arena, p, &.{})).len);
    // All of it erased: nothing left to warn about.
    const erased = try build(arena, p, testAnswers("sda", .auto), test_ids);
    try std.testing.expectEqual(@as(usize, 0), erased.plan.windows_kept.len);
    const one = try windows.kept(arena, p, &.{"/dev/sda2 (NTFS)"});
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("/dev/sda1 (NTFS)", one[0]);
    for (windows.keep_advice) |line| try std.testing.expect(line.len <= 76);
}

test "a kept root is not formatted, keeps its UUID and is checked before the install" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    const parts = [_]Partition{
        .{ .name = "nvme0n1p1", .path = "/dev/nvme0n1p1", .number = 1, .size = 512 * MiB, .fstype = "vfat", .uuid = "AAAA-0001", .partuuid = "e", .parttype = files.guid_esp },
        .{ .name = "nvme0n1p2", .path = "/dev/nvme0n1p2", .number = 2, .size = 100 * 1024 * MiB, .fstype = "ext4", .uuid = "old-root-uuid", .partuuid = "r", .parttype = files.guid_linux },
    };
    const disks = try arena.dupe(Disk, p.disks);
    for (disks) |*d| if (std.mem.eql(u8, d.name, "nvme0n1")) {
        d.table = "gpt";
        d.partitions = &parts;
    };
    p.disks = disks;
    var a = testAnswers("nvme0n1", .existing);
    a.root = "nvme0n1p2";
    a.esp = "nvme0n1p1";
    a.format_root = false;
    a.root_fs = .btrfs; // ignored: the partition's own filesystem counts
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(!contains(out, "mkfs."));
    try std.testing.expect(contains(out, "UUID=old-root-uuid  /          ext4"));
    const check = std.mem.indexOf(u8, out, "Check the kept root").?;
    try std.testing.expect(check < std.mem.indexOf(u8, out, "unsquashfs").?);
    try std.testing.expect(contains(out, "home/rescue"));

    a.bootloader = .@"systemd-boot";
    p.tools = &.{ "bootctl", "gen-systemd-boot" };
    p.paths = &.{"/usr/lib/systemd/boot/efi"};
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, p, a, test_ids)).refused, "systemd-boot") != null);
    a.bootloader = .dklilo;
    a.root = "nvme0n1p1";
    a.esp = null;
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, p, a, test_ids)).refused, "can't be kept as a root") != null);
}

test "a BIOS install keeps off a disk with Windows unless replace_windows_boot_code says so" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "bios-sata-windows.json");
    var a = testAnswers("sda", .existing);
    a.root = "sda2"; // sda1 (NTFS) stays
    a.replace_windows_boot_code = false;
    const no = try build(arena, p, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, no.refused, "replace_windows_boot_code = true") != null);
    try std.testing.expect(std.mem.indexOf(u8, no.refused, "/dev/sda1 (NTFS)") != null);
    // erase_windows is another permission: it does not give this one.
    try std.testing.expect(a.erase_windows);
    // With the setting, the plan is made and says what is at risk.
    const parts = try arena.dupe(Partition, p.findDisk("sda").?.partitions);
    for (parts) |*q| q.partuuid = q.name;
    const disks = try arena.dupe(Disk, p.disks);
    for (disks) |*d| if (std.mem.eql(u8, d.name, "sda")) {
        d.partitions = parts;
    };
    var ready = p;
    ready.disks = disks;
    var allowed = a;
    allowed.replace_windows_boot_code = true;
    try std.testing.expectEqual(@as(usize, 1), (try build(arena, ready, allowed, test_ids)).plan.boot_code_risk.len);
    // Also when BIOS is chosen after a UEFI boot.
    p.firmware = .uefi;
    a.firmware = .bios;
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, p, a, test_ids)).refused, "replace_windows_boot_code") != null);
    try std.testing.expectEqual(@as(usize, 1), (try windows.bootCodeAtRisk(arena, try loadFixture(arena, "bios-sata-windows.json"), a)).len);
    // Not on UEFI, not for a whole disk, and not when nothing of Windows's stays.
    try std.testing.expectEqual(@as(usize, 0), (try windows.bootCodeAtRisk(arena, p, a)).len);
    p.firmware = .bios;
    a.partitioning = .auto;
    try std.testing.expectEqual(@as(usize, 0), (try windows.bootCodeAtRisk(arena, p, a)).len);
    a.partitioning = .existing;
    a.mounts = &.{.{ .device = "/dev/sda1", .at = "/data", .format = true }};
    try std.testing.expectEqual(@as(usize, 0), (try windows.bootCodeAtRisk(arena, p, a)).len);
}

test "GRUB on BIOS: a drop-in for root=PARTUUID, grub-install into the disk, update-grub, nothing for dklilo" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "bios-sata-windows.json");
    p.tools = &.{ "grub-install", "update-grub" };
    p.paths = &.{"/usr/lib/grub/i386-pc"};
    var a = testAnswers("sda", .auto);
    a.bootloader = .grub;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "GRUB_DISABLE_LINUX_UUID=true"));
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target grub-install --target=i386-pc --recheck /dev/sda\n"));
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target update-grub\n"));
    try std.testing.expect(contains(out, "mount --rbind /sys /run/dkrescue-install/target/sys"));
    try std.testing.expect(contains(out, "umount -R /run/dkrescue-install/target/sys"));
    try std.testing.expect(std.mem.indexOf(u8, out, "mount --make-rslave /run/dkrescue-install/target/sys").? > std.mem.indexOf(u8, out, "mount --rbind /sys").?);
    try std.testing.expect(!contains(out, "dklilo install"));
    try std.testing.expect(!contains(out, "dklilo.conf"));
    try std.testing.expect(contains(out, "GRUB_DISABLE_OS_PROBER=false"));
    // /run/udev only, read-only, around update-grub
    const udev_mount = std.mem.indexOf(u8, out, "mount --bind -o ro /run/udev /run/dkrescue-install/target/run/udev\n").?;
    const update = std.mem.indexOf(u8, out, "target update-grub\n").?;
    const udev_umount = std.mem.indexOf(u8, out, "umount /run/dkrescue-install/target/run/udev\n").?;
    try std.testing.expect(udev_mount < update and update < udev_umount);
    try std.testing.expect(!contains(out, "bind /run /run/dkrescue-install"));
    var conditional: usize = 0;
    for (r.plan.steps) |s| if (std.mem.indexOf(u8, s.desc, "/run/udev") != null) {
        try std.testing.expectEqualStrings("/run/udev", s.when.exists[0]);
        conditional += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), conditional);
}

test "GRUB on UEFI installs for the x86_64-efi platform, ESP at /boot/efi" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    p.tools = &.{ "grub-install", "update-grub" };
    p.paths = &.{"/usr/lib/grub/x86_64-efi"};
    var a = testAnswers("nvme0n1", .auto);
    a.bootloader = .grub;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable"));
    try std.testing.expect(contains(out, "UUID=ABCD-1234  /boot/efi"));
}

test "systemd-boot: the ESP is /boot, the kernel files move onto it, bootctl and gen-systemd-boot run in the new system" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    p.tools = &.{ "bootctl", "gen-systemd-boot" };
    p.paths = &.{"/usr/lib/systemd/boot/efi"};
    var a = testAnswers("nvme0n1", .auto);
    a.bootloader = .@"systemd-boot";
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "UUID=ABCD-1234  /boot  vfat"));
    try std.testing.expectEqualStrings("/boot", r.plan.esp_at);
    try std.testing.expect(!contains(out, "/boot/efi"));
    try std.testing.expect(contains(out, "mount -o umask=0077 /dev/nvme0n1p2 /run/dkrescue-install/target/boot\n"));
    // efivars is writable in this fixture: a boot entry is made
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target bootctl install --esp-path=/boot\n"));
    try std.testing.expect(!contains(out, "--no-variables"));
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target gen-systemd-boot\n"));
    try std.testing.expect(contains(out, "SD_BOOT_CMDLINE=\"root=PARTUUID=aaaaaaaa-0000-0000-0000-000000000003 rootwait quiet\""));
    // the kernel files are moved before the ESP covers /boot, and the order of the whole thing holds
    const keep = std.mem.indexOf(u8, out, "boot-stash").?;
    const mnt = std.mem.indexOf(u8, out, "mount -o umask=0077 /dev/nvme0n1p2 /run/dkrescue-install/target/boot").?;
    const bootctl = std.mem.indexOf(u8, out, "bootctl install").?;
    try std.testing.expect(keep < mnt and mnt < bootctl);
}

test "a boot loader that cannot be used is refused with the reason; XFS gets a /boot under dklilo" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const base = try loadFixture(arena, "bios-sata-windows.json");
    var a = testAnswers("sda", .auto);
    a.bootloader = .grub;
    const no_grub = try build(arena, base, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, no_grub.refused, "the live disc is missing grub-install and update-grub (package grub)") != null);
    a.bootloader = .@"systemd-boot";
    const sd = try build(arena, base, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, sd.refused, "boots UEFI machines only") != null);

    // XFS: its own /boot under dklilo, on the root under GRUB
    var p = base;
    p.tools = &.{ "mkfs.xfs", "grub-install", "update-grub" };
    p.paths = &.{"/usr/lib/grub/i386-pc"};
    p.kernel_builtin = &.{"XFS_FS"};
    a.root_fs = .xfs;
    a.bootloader = .dklilo;
    const under_dklilo = try build(arena, p, a, test_ids);
    try std.testing.expect(contains(try dryRun(arena, under_dklilo.plan), "Format /boot (ext4)") or contains(try dryRun(arena, under_dklilo.plan), "mkfs.ext4"));
    a.bootloader = .grub;
    const under_grub = try build(arena, p, a, test_ids);
    try std.testing.expect(contains(try dryRun(arena, under_grub.plan), "mkfs.xfs -f -i nrext64=0,exchange=0 -n parent=0 -m uuid="));
}

test "a keymap becomes a dinit service linked into boot.d; none, no service" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = testAnswers("nvme0n1", .auto);
    a.keymap = "de";
    const with = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(with, "write /run/dkrescue-install/target/etc/dinit.d/keymap"));
    try std.testing.expect(contains(with, "/usr/share/keymaps/fenriros/ctrl-altgr-fn.map"));
    try std.testing.expect(contains(with, "write /run/dkrescue-install/target/boot/dklilo.conf"));
    try std.testing.expect(contains(with, "initrd = /boot/microcode.img"));
    // The installer writes no issue text of its own; only the image's target-issue is copied (when it exists).
    try std.testing.expect(!contains(with, "write /run/dkrescue-install/target/etc/issue"));
    try std.testing.expect(contains(with, "loadkeys -q de"));
    try std.testing.expect(contains(with, "ln -sf ../keymap /run/dkrescue-install/target/etc/dinit.d/boot.d/keymap"));
    a.keymap = null;
    const without = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!contains(without, "dinit.d/keymap"));
}

test "auto layout on BIOS installs the BIOS half" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "bios-sata-windows.json");
    const r = try build(arena, p, testAnswers("sda", .auto), test_ids);
    const out = try dryRun(arena, r.plan);
    // the conditions of the four dklilo.conf variants name the initramfs (a run-time string: rc.4 kept the list on a stack that was gone)
    try std.testing.expect(contains(out, "all of these exist: " ++ target ++ "/boot/microcode.img " ++ target ++ "/boot/initrd.img-"));
    try std.testing.expect(contains(out, "none of these exists: " ++ target ++ "/boot/microcode.img " ++ target ++ "/boot/initrd.img-"));
    try std.testing.expect(contains(out, "dklilo install-bios --yes /dev/sda\n"));
    try std.testing.expect(!contains(out, "install-uefi"));
    try std.testing.expect(contains(out, "mkfs.ext4 -F -U 11111111-2222-3333-4444-555555555555 /dev/sda3"));
}

test "refuses the live disk, a mounted disk and a disk too small" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    const live = try build(arena, p, testAnswers("sdb", .auto), test_ids);
    try std.testing.expect(contains(live.refused, "holds the live medium"));
    const mounted = try build(arena, p, testAnswers("sdc", .auto), test_ids);
    try std.testing.expect(contains(mounted.refused, "mounted"));
    const small = try build(arena, p, testAnswers("sdd", .auto), test_ids);
    try std.testing.expect(contains(small.refused, "minimum size"));
    const none = try build(arena, p, testAnswers("nope", .auto), test_ids);
    try std.testing.expect(contains(none.refused, "not found"));
}

test "existing partitions: wrong ESP type needs consent, then adds a part-type step" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-sata-fdisk.json");

    var a = testAnswers("sda", .existing);
    a.root = "sda2";
    a.esp = "sda1";
    const refused = try build(arena, p, a, test_ids);
    try std.testing.expect(contains(refused.refused, "set_esp_type"));

    a.set_esp_type = true;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "sfdisk --part-type /dev/sda 1 c12a7328-f81f-11d2-ba4b-00a0c93ec93b"));
    // The unformatted ESP keeps its own UUID and gets no mkfs; root is forced.
    try std.testing.expect(contains(out, "mkfs.ext4 -F -U "));
    try std.testing.expect(!contains(out, "mkfs.vfat"));
    try std.testing.expect(!contains(out, "wipefs"));
    try std.testing.expect(contains(out, "UUID=7E11-0A0A  /boot/efi"));
    // Its existing BOOTX64.EFI is never replaced: no --removable run.
    try std.testing.expect(!contains(out, "--removable"));
    // The part-type fix comes before the mkfs.
    try std.testing.expect(std.mem.indexOf(u8, out, "--part-type").? < std.mem.indexOf(u8, out, "mkfs.ext4").?);
}

test "existing partitions: root too small is refused" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-sata-fdisk.json");
    var a = testAnswers("sda", .existing);
    a.root = "sda1";
    a.esp = "sda2";
    const r = try build(arena, p, a, test_ids);
    try std.testing.expect(contains(r.refused, "at least"));
}

test "firmware = bios on a UEFI boot gives the BIOS install" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = testAnswers("nvme0n1", .auto);
    a.firmware = .bios;
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "dklilo install-bios --yes /dev/nvme0n1\n"));
    try std.testing.expect(!contains(out, "install-uefi"));
    a.bootloader = .@"systemd-boot";
    const sd = try build(arena, p, a, test_ids);
    try std.testing.expect(std.mem.indexOf(u8, sd.refused, "boots UEFI machines only") != null);
}

/// The SATA fixture with a second disk (/dev/sdb: a kept ext4, an unformatted one, a small one)
/// and a spare partition on the target disk for /boot.
fn twoDisks(arena: Allocator) !Probe {
    var p = try loadFixture(arena, "uefi-sata-fdisk.json");
    var first = p.findDisk("sda").?;
    var on_first: std.ArrayList(Partition) = .empty;
    try on_first.appendSlice(arena, first.partitions);
    try on_first.append(arena, .{ .name = "sda3", .path = "/dev/sda3", .number = 3, .size = 1024 * MiB, .partuuid = "cccc-3" });
    first.partitions = on_first.items;
    const second: Disk = .{ .name = "sdb", .path = "/dev/sdb", .kind = "disk", .size = 100 * 1024 * MiB, .table = "gpt", .partitions = try arena.dupe(Partition, &.{
        .{ .name = "sdb1", .path = "/dev/sdb1", .number = 1, .size = 40 * 1024 * MiB, .fstype = "ext4", .uuid = "kept-home-uuid" },
        .{ .name = "sdb2", .path = "/dev/sdb2", .number = 2, .size = 40 * 1024 * MiB },
        .{ .name = "sdb3", .path = "/dev/sdb3", .number = 3, .size = 100 * MiB, .fstype = "vfat", .uuid = "AAAA-BBBB" },
    }) };
    p.disks = try arena.dupe(Disk, &.{ first, second });
    return p;
}

fn mountAnswers(mounts: []const mounts_mod.Mount) Answers {
    var a = testAnswers("sda", .existing);
    a.root = "sda2";
    a.esp = "sda1";
    a.set_esp_type = true;
    a.mounts = mounts;
    return a;
}

test "extra mounts on two disks: formatted or kept, in fstab, mounted before the copy" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try twoDisks(arena);
    // Given out of order: /var/log has to be mounted inside /var.
    var a = mountAnswers(&.{
        .{ .device = "sdb2", .at = "/var/log", .format = true },
        .{ .device = "sda3", .at = "/var", .format = true, .fs = .ext4 },
        .{ .device = "/dev/sdb1", .at = "/home", .options = "defaults,noatime,nofail" },
    });
    a.root_options = "noatime";
    const plan = (try build(arena, p, a, test_ids)).plan;
    const out = try dryRun(arena, plan);
    try std.testing.expect(!contains(out, "mkfs.ext4 -F -L dkdata -U kept-home-uuid"));
    try std.testing.expect(!contains(out, "/dev/sdb1 kept"));
    try std.testing.expect(contains(out, "UUID=kept-home-uuid  /home  ext4  defaults,noatime,nofail  0 2\n"));
    try std.testing.expect(contains(out, "  /          ext4  noatime"));
    try std.testing.expect(contains(out, "mount -o defaults,noatime,nofail /dev/sdb1 /run/dkrescue-install/optcheck"));
    const var_at = std.mem.indexOf(u8, out, "mount /dev/sda3 /run/dkrescue-install/target/var\n").?;
    // Asked-for options are used for the install's own mounts too, writable.
    try std.testing.expect(contains(out, "mount -o 'defaults,noatime,nofail,rw,exec,suid,dev' /dev/sdb1 /run/dkrescue-install/target/home\n") or
        contains(out, "mount -o defaults,noatime,nofail,rw,exec,suid,dev /dev/sdb1 /run/dkrescue-install/target/home\n"));
    try std.testing.expect(contains(out, "noatime,rw,exec,suid,dev"));
    try std.testing.expectEqualStrings("noatime", plan.root_options.?);
    const log_at = std.mem.indexOf(u8, out, "mount /dev/sdb2 /run/dkrescue-install/target/var/log\n").?;
    const copy = std.mem.indexOf(u8, out, "unsquashfs").?;
    try std.testing.expect(var_at < log_at and log_at < copy);
    // The root's own /var/log is made before /var hides it: the boot's mount service logs there.
    try std.testing.expect(std.mem.indexOf(u8, out, "mkdir -p /run/dkrescue-install/target/var/log\n").? < var_at);
    try std.testing.expect(std.mem.indexOf(u8, out, "optcheck").? < copy);
    try std.testing.expect(std.mem.indexOf(u8, out, "umount /run/dkrescue-install/target/var/log").? < std.mem.indexOf(u8, out, "umount /run/dkrescue-install/target/var\n").?);
    // The boot's mount log moves to /run, once, after the copy that brings the service file.
    const relog = std.mem.indexOf(u8, out, "logfile = /run/dinit-filesystems.log").?;
    try std.testing.expect(relog > copy);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "logfile = /run/dinit-filesystems.log"));
    // The kept /home is looked at before anything is formatted, and the copy leaves it out.
    try std.testing.expect(std.mem.indexOf(u8, out, "the kept /home already has").? < std.mem.indexOf(u8, out, "mkfs").?);
    const line = out[copy..std.mem.indexOfScalarPos(u8, out, copy, '\n').?];
    try std.testing.expect(contains(line, "-excludes ") and std.mem.endsWith(u8, line, " home"));
    try std.testing.expectEqual(@as(usize, 3), plan.mounts.len);
    try std.testing.expectEqual(@as(usize, 1), plan.other_formats.len);
    try std.testing.expectEqualStrings("/dev/sdb2", plan.other_formats[0]);
}

test "a separate /boot: before /boot/efi, and dklilo's paths are relative to it" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try twoDisks(arena);
    const a = mountAnswers(&.{.{ .device = "sda3", .at = "/boot", .format = true }});
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    // Without a separate /var the image's log file stays where it is.
    try std.testing.expect(!contains(out, "dinit-filesystems.log"));
    try std.testing.expect(contains(out, "image = /vmlinuz-"));
    try std.testing.expect(!contains(out, "image = /boot/"));
    try std.testing.expect(std.mem.indexOf(u8, out, "target/boot\n").? < std.mem.indexOf(u8, out, "target/boot/efi\n").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "  /boot  ext4").? < std.mem.indexOf(u8, out, "  /boot/efi  vfat").?);
    // On BIOS dklilo is told which partition has its configuration.
    var bios = a;
    bios.firmware = .bios;
    bios.bootloader = .dklilo;
    const disks = try arena.dupe(Disk, p.disks);
    disks[0].table = "dos";
    p.disks = disks;
    const b = try dryRun(arena, (try build(arena, p, bios, test_ids)).plan);
    try std.testing.expect(contains(b, "dklilo install-bios --yes --config-partition 3 /dev/sda\n"));
}

test "kept partitions are left out of the copy and, but for /home, of the labelling" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try twoDisks(arena);
    const data = try dryRun(arena, (try build(arena, p, mountAnswers(&.{.{ .device = "sdb1", .at = "/srv/data" }}), test_ids)).plan);
    const copy = std.mem.indexOf(u8, data, "unsquashfs -percentage").?;
    const line = data[copy..std.mem.indexOfScalarPos(u8, data, copy, '\n').?];
    try std.testing.expect(contains(line, "-excludes ") and std.mem.endsWith(u8, line, " srv/data"));
    try std.testing.expect(contains(data, "-e /run/dkrescue-install/target/srv/data"));
    // Not about /home: no look at it beforehand.
    try std.testing.expect(!contains(data, "the kept /home already has"));

    const home = try dryRun(arena, (try build(arena, p, mountAnswers(&.{.{ .device = "sdb1", .at = "/home" }}), test_ids)).plan);
    try std.testing.expect(!contains(home, "-e /run/dkrescue-install/target/home"));
    // A formatted partition takes the image's files like the root does.
    const fresh = try dryRun(arena, (try build(arena, p, mountAnswers(&.{.{ .device = "sdb2", .at = "/srv", .format = true }}), test_ids)).plan);
    try std.testing.expect(!contains(fresh, "-excludes"));
    try std.testing.expect(!contains(fresh, "-e /run/dkrescue-install/target/srv"));
}

test "a kept /home with an ssh key to set up: an old .ssh there is looked for first" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try twoDisks(arena);
    p.services = (try loadFixture(arena, "uefi-services.json")).services;
    var a = mountAnswers(&.{.{ .device = "sdb1", .at = "/home" }});
    a.ssh = .{ .generate_key = true, .password_auth = true };
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    const dot_ssh = try std.fmt.allocPrint(arena, "no {s}/.ssh", .{a.user});
    try std.testing.expect(std.mem.indexOf(u8, out, dot_ssh).? < std.mem.indexOf(u8, out, "mkfs").?);
}

test "nothing is mounted inside the live user's or the new user's home" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try twoDisks(arena);
    for ([_][]const u8{ p.live_user, testAnswers("sda", .existing).user }) |name| {
        for ([_][]const u8{ "", "/data" }) |below| {
            const at = try std.fmt.allocPrint(arena, "/home/{s}{s}", .{ name, below });
            const r = try build(arena, p, mountAnswers(&.{.{ .device = "sdb2", .at = at, .format = true }}), test_ids);
            try std.testing.expect(r == .refused and contains(r.refused, "home directory of the"));
        }
    }
    const other = try build(arena, p, mountAnswers(&.{.{ .device = "sdb2", .at = "/home/shared", .format = true }}), test_ids);
    try std.testing.expect(other == .plan);
}

test "extra mounts that are refused" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try twoDisks(arena);
    const cases = [_]struct { m: []const mounts_mod.Mount, why: []const u8 }{
        .{ .m = &.{.{ .device = "sdb2", .at = "/usr", .format = true }}, .why = "must stay on the root" },
        .{ .m = &.{.{ .device = "sdb1", .at = "/var" }}, .why = "must be formatted" },
        .{ .m = &.{.{ .device = "sdb2", .at = "/data" }}, .why = "has no filesystem" },
        .{ .m = &.{.{ .device = "sdb3", .at = "/home" }}, .why = "can't be on FAT" },
        .{ .m = &.{.{ .device = "sda2", .at = "/home", .format = true }}, .why = "already the root" },
        .{ .m = &.{.{ .device = "sda1", .at = "/home", .format = true }}, .why = "already the root, the ESP" },
        .{ .m = &.{ .{ .device = "sdb1", .at = "/a" }, .{ .device = "sdb1", .at = "/b" } }, .why = "two mount points" },
        .{ .m = &.{ .{ .device = "sdb1", .at = "/a" }, .{ .device = "sdb2", .at = "/a", .format = true } }, .why = "two partitions" },
        .{ .m = &.{.{ .device = "sdb2", .at = "/boot", .format = true }}, .why = "must be on the disk being installed to" },
        .{ .m = &.{.{ .device = "sda3", .at = "/boot", .format = true, .fs = .xfs }}, .why = "can't be used for /boot" },
        .{ .m = &.{.{ .device = "sdz1", .at = "/a" }}, .why = "not a partition" },
        .{ .m = &.{.{ .device = "sdb1", .at = "/a", .options = "x y" }}, .why = "options for /a" },
    };
    for (cases) |c| {
        const r = try build(arena, p, mountAnswers(c.m), test_ids);
        std.testing.expect(r == .refused and contains(r.refused, c.why)) catch |e| {
            std.debug.print("wanted '{s}', got {s}\n", .{ c.why, if (r == .refused) r.refused else "a plan" });
            return e;
        };
    }
}

test "swap on existing partitions: made with mkswap or kept, one fstab line each, never mounted, copied or labelled" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try twoDisks(arena);
    // A second disk with swap space already on it, as cfdisk's "Linux swap" and mkswap leave it.
    const disks = try arena.dupe(Disk, p.disks);
    var parts: std.ArrayList(Partition) = .empty;
    try parts.appendSlice(arena, disks[1].partitions);
    try parts.append(arena, .{ .name = "sdb4", .path = "/dev/sdb4", .number = 4, .size = 4096 * MiB, .fstype = "swap", .uuid = "kept-swap-uuid", .parttype = "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f" });
    disks[1].partitions = parts.items;
    p.disks = disks;

    const made = try build(arena, p, mountAnswers(&.{.{ .device = "sda3", .at = "swap", .format = true }}), test_ids);
    const out = try dryRun(arena, made.plan);
    const uuid = try extraUuid(arena, test_ids, "/dev/sda3");
    const mkswap = std.mem.indexOf(u8, out, try std.fmt.allocPrint(arena, "mkswap -L swap -U {s} /dev/sda3\n", .{uuid})).?;
    try std.testing.expect(mkswap < std.mem.indexOf(u8, out, "unsquashfs").?);
    try std.testing.expect(contains(out, try std.fmt.allocPrint(arena, "UUID={s}  none  swap  defaults  0 0\n", .{uuid})));
    try std.testing.expect(!contains(out, "target/swap") and !contains(out, "mount /dev/sda3") and !contains(out, "-excludes"));
    try std.testing.expectEqual(@as(usize, 0), made.plan.mounts.len);
    try std.testing.expectEqual(@as(usize, 0), made.plan.other_formats.len);
    try std.testing.expect(hasName(made.plan.programs, "mkswap"));

    // Kept: its own UUID, no mkswap. Any number of swap partitions, beside ordinary mounts.
    const kept = try build(arena, p, mountAnswers(&.{ .{ .device = "sdb4", .at = "swap" }, .{ .device = "sdb2", .at = "swap", .format = true }, .{ .device = "sdb1", .at = "/home" } }), test_ids);
    const k = try dryRun(arena, kept.plan);
    try std.testing.expect(contains(k, "UUID=kept-swap-uuid  none  swap  defaults  0 0\n"));
    try std.testing.expect(!contains(k, "/dev/sdb4"));
    try std.testing.expect(contains(k, "mkswap -L swap -U ") and contains(k, " /dev/sdb2\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, k, "mkswap"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, k, "  none  swap  defaults  0 0\n"));
    // A formatted swap on another disk is named for the confirmation like any other; the kept /home is mounted.
    try std.testing.expectEqual(@as(usize, 1), kept.plan.other_formats.len);
    try std.testing.expectEqualStrings("/dev/sdb2", kept.plan.other_formats[0]);
    try std.testing.expectEqual(@as(usize, 1), kept.plan.mounts.len);

    const cases = [_]struct { m: []const mounts_mod.Mount, why: []const u8 }{
        .{ .m = &.{.{ .device = "sda2", .at = "swap", .format = true }}, .why = "already the root" },
        .{ .m = &.{.{ .device = "sda1", .at = "swap", .format = true }}, .why = "already the root, the ESP" },
        .{ .m = &.{.{ .device = "sdb2", .at = "swap" }}, .why = "not swap space: format it" },
        .{ .m = &.{.{ .device = "sdb1", .at = "swap" }}, .why = "holds ext4, not swap space" },
        .{ .m = &.{ .{ .device = "sdb4", .at = "swap" }, .{ .device = "/dev/sdb4", .at = "swap" } }, .why = "two mount points" },
    };
    for (cases) |c| {
        const r = try build(arena, p, mountAnswers(c.m), test_ids);
        std.testing.expect(r == .refused and contains(r.refused, c.why)) catch |e| {
            std.debug.print("wanted '{s}', got {s}\n", .{ c.why, if (r == .refused) r.refused else "a plan" });
            return e;
        };
    }
    // The installer's own layouts make no swap (SPEC.md 5.3.1), also not on another drive beside them.
    var auto = testAnswers("sda", .auto);
    auto.mounts = &.{.{ .device = "sdb4", .at = "swap" }};
    const r = try build(arena, p, auto, test_ids);
    try std.testing.expect(r == .refused and contains(r.refused, "only with existing partitions"));
}

test "existing partitions on BIOS/MBR installs without an ESP" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "bios-mbr-fdisk.json");
    var a = testAnswers("vda", .existing);
    a.root = "vda1";
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "dklilo install-bios --yes /dev/vda\n"));
    try std.testing.expect(!contains(out, "/boot/efi"));
}

test "UEFI without writable efivars falls back to removable-only" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    p.efivars_rw = false;
    const r = try build(arena, p, testAnswers("nvme0n1", .auto), test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "dklilo install-uefi --yes --removable /run/dkrescue-install/target/boot/efi"));
    try std.testing.expect(!contains(out, "install-uefi --yes /run"));
}

// ---------------------------------------------------------------- tests: config

fn svcAnswers() Answers {
    return testAnswers("nvme0n1", .auto);
}

fn buildSvc(arena: Allocator, a: Answers) !Result {
    const p = try loadFixture(arena, "uefi-services.json");
    return build(arena, p, a, test_ids);
}

test "issue: the image's target-issue is copied when it exists, nothing is written otherwise" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const r = try buildSvc(arena, svcAnswers());
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "cp -f /etc/dkinstaller/target-issue /run/dkrescue-install/target/etc/issue"));
    try std.testing.expect(contains(out, "runs only if all of these exist: /etc/dkinstaller/target-issue"));
    // It is the only step that writes /etc/issue, and it comes after the packages' copy of the system.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "target/etc/issue"));
    try expectSoft(r.plan, "target-issue", 1);
}

test "target-repositories and dksysconf: conditional, soft, before the initramfs and the labelling" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const r = try buildSvc(arena, svcAnswers());
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "cp -f /etc/dkinstaller/target-repositories /run/dkrescue-install/target/etc/apk/repositories"));
    const sys = std.mem.indexOf(u8, out, "dksysconf --color=never --root /run/dkrescue-install/target run --all").?;
    // The final labelling (an earlier one, before the users, labels only the copy).
    try std.testing.expect(sys < std.mem.lastIndexOf(u8, out, "setfiles").?);
    try std.testing.expect(sys < std.mem.indexOf(u8, out, "dkinitramfs").?);
    try expectSoft(r.plan, "target-repositories", 1);
    try expectSoft(r.plan, "dksysconf", 1);
    for (r.plan.programs) |prog| try std.testing.expect(!std.mem.eql(u8, prog, "dksysconf"));
}

test "the automatic layout's ESP: 1 GiB on a big disk, 512 MiB on a small one, with and without /boot" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.luks = true;
    const disks = try arena.dupe(Disk, p.disks);
    p.disks = disks;
    const i = for (disks, 0..) |d, n| {
        if (std.mem.eql(u8, d.name, "nvme0n1")) break n;
    } else unreachable;
    for ([_]?[]const u8{ null, "correct horse" }) |pw| {
        var a = svcAnswers();
        a.encrypt_passphrase = pw;
        for ([_]struct { size: u64, esp: []const u8 }{ .{ .size = 500 * 1024 * MiB, .esp = "size=1024MiB" }, .{ .size = 20 * 1024 * MiB, .esp = "size=512MiB" } }) |c| {
            disks[i].size = c.size;
            const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
            try std.testing.expect(contains(out, c.esp));
            try std.testing.expectEqual(pw != null, contains(out, "size=2GiB"));
        }
    }
}

test "encrypted root: the layout, a hidden passphrase, a required initramfs and the mapper in dklilo.conf" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    a.encrypt_passphrase = "correct horse";
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "can't boot an encrypted root"));
    p.luks = true;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(!contains(out, "correct horse"));
    try std.testing.expect(contains(out, "size=2GiB"));
    try std.testing.expect(contains(out, "cryptsetup luksFormat --type luks2 --batch-mode --uuid "));
    try std.testing.expect(contains(out, "--key-file - /dev/nvme0n1p4"));
    const name = r.plan.luks.?.name;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "/dev/mapper/{s}", .{name}), r.plan.root_dev);
    try std.testing.expect(contains(out, try std.fmt.allocPrint(arena, "root = /dev/mapper/{s}\n", .{name})));
    try std.testing.expect(contains(out, "rd.luks.uuid="));
    try std.testing.expect(!contains(out, "root = PARTUUID="));
    try std.testing.expect(contains(out, "image = /vmlinuz-"));
    try std.testing.expect(std.mem.indexOf(u8, out, "cryptsetup close").? > std.mem.lastIndexOf(u8, out, "umount /run/dkrescue-install/target\n").?);
    var stdin_ok = false;
    for (r.plan.steps) |s| switch (s.action) {
        .command => |c| {
            if (std.mem.eql(u8, c.argv[0], "cryptsetup") and c.stdin != null) {
                // Not a byte more than was typed.
                try std.testing.expectEqualStrings("correct horse", c.stdin.?);
                try std.testing.expect(c.secret_stdin);
                stdin_ok = true;
            }
            if (c.argv.len > 2 and std.mem.eql(u8, c.argv[2], "dkinitramfs")) try std.testing.expect(!s.soft and s.when.isEmpty());
        },
        else => {},
    };
    try std.testing.expect(stdin_ok);
    // Only the whole disk with dklilo, and a passphrase worth the name.
    a.encrypt_passphrase = "short";
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "at least 8"));
    a.encrypt_passphrase = "correct horse";
    p.rootfs_size = 1 << 30;
    const disks = try arena.dupe(Disk, p.disks);
    for (disks) |*d| d.size = probe_mod.minDiskSize(1 << 30);
    p.disks = disks;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "is too small"));
}

test "ZFS root: pool and datasets, host id before the initramfs, no fstab line for /, exported at the end" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.tools = &.{ "zpool", "zfs" };
    var a = svcAnswers();
    a.root_fs = .zfs;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "zfs-initramfs"));
    p.zfs = true;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "zfs service"));
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(r.plan.zfs);
    try std.testing.expect(contains(out, "zpool create -f -o ashift=12 -O compression=lz4"));
    try std.testing.expect(contains(out, "-R /run/dkrescue-install/target rpool /dev/disk/by-partuuid/"));
    try std.testing.expect(std.mem.indexOf(u8, out, "zfs mount rpool/ROOT/fenriros").? < std.mem.indexOf(u8, out, "unsquashfs").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "zgenhostid -f -o /run/dkrescue-install/target/etc/hostid").? < std.mem.indexOf(u8, out, "dkinitramfs").?);
    try std.testing.expect(contains(out, "root = ZFS=rpool/ROOT/fenriros\n"));
    try std.testing.expect(contains(out, "image = /vmlinuz-"));
    try std.testing.expect(contains(out, "boot.d/zfs"));
    try std.testing.expect(!contains(out, "  /          zfs"));
    try std.testing.expect(!contains(out, "umount /run/dkrescue-install/target\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "zpool export rpool").? > std.mem.indexOf(u8, out, "setfiles").?);
    a.encrypt_passphrase = "correct horse";
    p.luks = true;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "not offered with ZFS"));
}

test "ZFS is removed from a system that has no use for it" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    const a = svcAnswers();
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    const del = std.mem.indexOf(u8, out, "del zfs zfs-initramfs").?;
    try std.testing.expect(del < std.mem.indexOf(u8, out, "dksysconf --color=never --root").?);
    try std.testing.expect(del < std.mem.indexOf(u8, out, "dkinitramfs").?);
    // A pool on another disk stays usable.
    const disks = try arena.alloc(Disk, p.disks.len + 1);
    @memcpy(disks[0..p.disks.len], p.disks);
    var other = p.disks[0];
    other.name = "sdz";
    other.path = "/dev/sdz";
    const parts = try arena.dupe(Partition, &.{.{ .name = "sdz1", .path = "/dev/sdz1", .number = 1, .size = 1 << 30, .fstype = "zfs_member" }});
    other.partitions = parts;
    disks[p.disks.len] = other;
    p.disks = disks;
    try std.testing.expect(!contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "del zfs"));
}

test "two kernels: ZFS boots the one its module is built for and removes the other; without ZFS, the newest" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.kernel = "vmlinuz-7.4-FenrirOS";
    p.kernels = &.{
        .{ .package = "linux", .image = "vmlinuz-7.4-FenrirOS", .release = "7.4.0-FenrirOS" },
        .{ .package = "linux-zfs", .image = "vmlinuz-7.3-FenrirOS-zfs", .release = "7.3.11-FenrirOS-zfs", .zfs = true },
    };
    p.tools = &.{ "zpool", "zfs" };
    p.zfs = true;
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    var a = svcAnswers();
    // Without ZFS: the newest kernel; zfs goes (and linux-zfs with it, by apk), linux stays.
    var out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "dkinitramfs --release 7.4.0-FenrirOS --name 7.4-FenrirOS"));
    try std.testing.expect(contains(out, "del zfs zfs-initramfs"));
    try std.testing.expect(!contains(out, "cryptsetup-initramfs linux"));
    // A ZFS root: linux-zfs's kernel, and linux removed with the live disc's packages.
    a.root_fs = .zfs;
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "dkinitramfs --release 7.3.11-FenrirOS-zfs --name 7.3-FenrirOS-zfs"));
    try std.testing.expect(contains(out, "image = /vmlinuz-7.3-FenrirOS-zfs"));
    try std.testing.expect(!contains(out, "vmlinuz-7.4"));
    try std.testing.expect(contains(out, "systemd-boot cryptsetup-initramfs linux\n"));
    try std.testing.expect(!contains(out, "del zfs"));
}

test "two kernels whose image names mislead: without ZFS the 7.4 one, never the ZFS one" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    // What the probe's name ordering picks from "vmlinuz-7-FenrirOS" and "vmlinuz-7.3-FenrirOS-zfs".
    p.kernel = "vmlinuz-7.3-FenrirOS-zfs";
    p.kernels = &.{
        .{ .package = "linux", .image = "vmlinuz-7-FenrirOS", .release = "7.4.0-FenrirOS" },
        .{ .package = "linux-zfs", .image = "vmlinuz-7.3-FenrirOS-zfs", .release = "7.3.11-FenrirOS-zfs", .zfs = true },
    };
    p.tools = &.{ "zpool", "zfs" };
    p.zfs = true;
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    var a = svcAnswers();
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "dkinitramfs --release 7.4.0-FenrirOS --name 7-FenrirOS"));
    try std.testing.expect(!contains(out, "vmlinuz-7.3-FenrirOS-zfs"));
    a.root_fs = .zfs;
    try std.testing.expect(contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "dkinitramfs --release 7.3.11-FenrirOS-zfs"));
    // The guard: a ZFS kernel for a system without ZFS is refused when there is another.
    try std.testing.expectEqualStrings("vmlinuz-7-FenrirOS", zfsKernelWithoutZfs(p.kernels, "vmlinuz-7.3-FenrirOS-zfs", false).?);
    try std.testing.expect(zfsKernelWithoutZfs(p.kernels, "vmlinuz-7.3-FenrirOS-zfs", true) == null);
    try std.testing.expect(zfsKernelWithoutZfs(p.kernels, "vmlinuz-7-FenrirOS", false) == null);
    try std.testing.expect(zfsKernelWithoutZfs(p.kernels[1..], "vmlinuz-7.3-FenrirOS-zfs", false) == null);
}

test "unattended encryption: only the encrypted passphrase is written, before the disk is erased" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.luks = true;
    var a = svcAnswers();
    a.encrypt_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample";
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "could not be made"));
    a.encrypt_passphrase = "aaaaa-bbbbb-ccccc";
    a.encrypted_passphrase = "-----BEGIN AGE ENCRYPTED FILE-----\nxyz\n";
    a.encrypt_key_output = "/run/keys/host.age";
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!contains(out, "aaaaa-bbbbb-ccccc"));
    try std.testing.expect(std.mem.indexOf(u8, out, "write /run/keys/host.age").? < std.mem.indexOf(u8, out, "wipefs").?);
    try std.testing.expect(contains(out, "write /run/dkrescue-install/target/boot/disk-passphrase.age"));
}

/// The arguments of the setfiles step after the file_contexts path: what gets labelled.
fn labelled(plan: Plan) []const []const u8 {
    for (plan.steps) |s| switch (s.action) {
        .command => |c| {
            var seen = false;
            for (c.argv) |arg| if (std.mem.eql(u8, arg, "setfiles")) {
                seen = true;
            };
            if (!seen) continue;
            for (c.argv, 0..) |arg, i| if (std.mem.eql(u8, arg, selinux_file_contexts)) return c.argv[i + 1 ..];
        },
        else => {},
    };
    return &.{};
}

test "every filesystem of the new system is named for labelling, and the sbin programs are looked for" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    const plain = (try build(arena, p, a, test_ids)).plan;
    try std.testing.expectEqual(@as(usize, 1), labelled(plain).len);
    const out = try dryRun(arena, plain);
    try std.testing.expect(contains(out, "/run/dkrescue-install/target/usr/sbin/dkinitramfs"));
    try std.testing.expect(contains(out, "/run/dkrescue-install/target/usr/sbin/dksysconf"));
    // An encrypted root has its own /boot.
    p.luks = true;
    a.encrypt_passphrase = "correct horse";
    var got = labelled((try build(arena, p, a, test_ids)).plan);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("/run/dkrescue-install/target/boot", got[1]);
    // ZFS: /boot and the /home dataset.
    a.encrypt_passphrase = null;
    a.root_fs = .zfs;
    p.zfs = true;
    p.tools = &.{ "zpool", "zfs" };
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    got = labelled((try build(arena, p, a, test_ids)).plan);
    try std.testing.expectEqual(@as(usize, 5), got.len);
    try std.testing.expectEqualStrings("/run/dkrescue-install/target/home", got[2]);
    try std.testing.expectEqualStrings("/run/dkrescue-install/target/var/log", got[4]);
}

test "other drives beside a whole-disk install" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    // Give the machine a second disk with one ext4 partition.
    const disks = try arena.alloc(Disk, p.disks.len + 1);
    @memcpy(disks[0..p.disks.len], p.disks);
    var second = p.findDisk(a.disk).?;
    second.name = "sdz";
    second.path = "/dev/sdz";
    const parts = try arena.alloc(Partition, 1);
    parts[0] = .{ .name = "sdz1", .path = "/dev/sdz1", .number = 1, .size = 8 << 30, .fstype = "ext4", .uuid = "99999999-0000-0000-0000-000000000001" };
    second.partitions = parts;
    disks[p.disks.len] = second;
    p.disks = disks;

    // Kept: in fstab with the defaults, and nothing formats it.
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/data" }};
    const kept = (try build(arena, p, a, test_ids)).plan;
    const out = try dryRun(arena, kept);
    try std.testing.expect(contains(out, "UUID=99999999-0000-0000-0000-000000000001  /data  ext4  defaults,noatime,nofail  0 2"));
    try std.testing.expect(!contains(out, "Format /dev/sdz1"));
    try std.testing.expectEqual(@as(usize, 0), kept.other_formats.len);
    // Formatted: named for the confirmation.
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/data", .format = true }};
    const formatted = (try build(arena, p, a, test_ids)).plan;
    try std.testing.expectEqualStrings("/dev/sdz1", formatted.other_formats[0]);
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/var", .format = true }};
    try std.testing.expect(!contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "chown dakota /var"));
    // Windows data on that drive is not formatted unless that was asked for.
    parts[0].fstype = "ntfs";
    a.erase_windows = false;
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
    parts[0].fstype = "ext4";
    // A ZFS root gets no /home dataset when a drive is mounted there.
    p.zfs = true;
    p.tools = &.{ "zpool", "zfs", "mkfs.ext4" };
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    a.root_fs = .zfs;
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/home" }};
    const zfs = (try build(arena, p, a, test_ids)).plan;
    try std.testing.expect(!contains(try dryRun(arena, zfs), "mountpoint=/home"));
    try std.testing.expectEqual(@as(usize, 5), labelled(zfs).len);
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/home/x" }};
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
}

/// The fixture's machine with an image and live system that have ZFS.
fn withZfs(arena: Allocator, name: []const u8) !Probe {
    var p = try loadFixture(arena, name);
    p.tools = &.{ "zpool", "zfs", "mkfs.xfs" };
    p.zfs = true;
    p.initramfs = true;
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    return p;
}

test "a root dklilo can't read gets its own /boot on the whole disk, and a module root requires the initramfs" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try withZfs(arena, "uefi-nvme-blank.json");
    var a = testAnswers("nvme0n1", .auto);
    a.root_fs = .xfs;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "size=2GiB"));
    try std.testing.expect(contains(out, "/dev/nvme0n1p4\n"));
    try std.testing.expect(contains(out, "image = /vmlinuz-"));
    for (r.plan.steps) |s| switch (s.action) {
        .command => |c| if (c.argv.len > 2 and std.mem.eql(u8, c.argv[2], "dkinitramfs")) try std.testing.expect(!s.soft and s.when.isEmpty()),
        .write_file => |f| if (std.mem.endsWith(u8, f.path, "dklilo.conf")) try std.testing.expect(contains(f.contents, "initrd.img-")),
        else => {},
    };
    // Built in, the initramfs is optional again.
    p.kernel_builtin = &.{"XFS_FS"};
    for ((try build(arena, p, a, test_ids)).plan.steps) |s| switch (s.action) {
        .command => |c| if (c.argv.len > 2 and std.mem.eql(u8, c.argv[2], "dkinitramfs")) try std.testing.expect(s.soft),
        else => {},
    };
}

test "ZFS and XFS roots in free space come with a /boot partition" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try withZfs(arena, "uefi-nvme-windows-free.json");
    var a = testAnswers("nvme0n1", .@"free-space");
    a.root_fs = .zfs;
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "sfdisk --append"));
    try std.testing.expect(contains(out, "type=" ++ files.guid_zfs));
    try std.testing.expect(contains(out, "Format /boot (ext4)") or contains(out, "mkfs.ext4"));
    try std.testing.expect(contains(out, "zpool create"));
    try std.testing.expect(contains(out, "root = ZFS=rpool/ROOT/fenriros"));
    try std.testing.expect(contains(out, "zpool export rpool"));
    try std.testing.expect(!contains(out, "wipefs"));
    try std.testing.expect(!contains(out, "mkfs.vfat"));
    a.root_fs = .xfs;
    const x = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(x, "mkfs.xfs"));
    try std.testing.expect(contains(x, "mkfs.ext4"));
    try std.testing.expect(!contains(x, "zpool create"));
}

test "ZFS on one existing partition needs a /boot partition and touches no other" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try withZfs(arena, "uefi-services.json");
    const disks = try arena.alloc(Disk, p.disks.len + 1);
    @memcpy(disks[0..p.disks.len], p.disks);
    const parts = try arena.alloc(Partition, 3);
    parts[0] = .{ .name = "sdz1", .path = "/dev/sdz1", .number = 1, .size = 512 * MiB, .fstype = "vfat", .uuid = "ABCD-0001", .partuuid = "bbbbbbbb-01", .parttype = files.guid_esp };
    parts[1] = .{ .name = "sdz2", .path = "/dev/sdz2", .number = 2, .size = 1024 * MiB, .partuuid = "bbbbbbbb-02" };
    parts[2] = .{ .name = "sdz3", .path = "/dev/sdz3", .number = 3, .size = 64 << 30, .partuuid = "bbbbbbbb-03" };
    disks[p.disks.len] = .{ .name = "sdz", .path = "/dev/sdz", .kind = "disk", .size = 70 << 30, .table = "gpt", .partitions = parts };
    p.disks = disks;
    var a = testAnswers("sdz", .existing);
    a.root_fs = .zfs;
    a.root = "sdz3";
    a.esp = "sdz1";
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "separate /boot"));
    a.mounts = &.{.{ .device = "/dev/sdz2", .at = "/boot", .format = true }};
    const r = try build(arena, p, a, test_ids);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "wipefs -a /dev/sdz3\n"));
    try std.testing.expect(contains(out, "/dev/disk/by-partuuid/bbbbbbbb-03"));
    try std.testing.expect(!contains(out, "sfdisk --wipe-partitions"));
    try std.testing.expect(contains(out, "zfs mount rpool/ROOT/fenriros"));
    try std.testing.expect(contains(out, "root = ZFS=rpool/ROOT/fenriros"));
    a.root_options = "noatime";
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "no fstab line"));
    a.root_options = null;
    // A second pool of the same name would stop the boot.
    parts[1] = .{ .name = "sdz2", .path = "/dev/sdz2", .number = 2, .size = 1024 * MiB, .partuuid = "bbbbbbbb-02" };
    const more = try arena.alloc(Partition, 4);
    @memcpy(more[0..3], parts);
    more[3] = .{ .name = "sdz4", .path = "/dev/sdz4", .number = 4, .size = 1 << 30, .fstype = "zfs_member", .label = "rpool" };
    disks[disks.len - 1].partitions = more;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "pool named rpool"));
}

test "an NTFS partition shrunk without its filesystem stops the install before anything is written" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-windows-free.json");
    var a = testAnswers("nvme0n1", .@"free-space");
    const disks = try arena.dupe(Disk, p.disks);
    for (disks) |*d| {
        const parts = try arena.dupe(Partition, d.partitions);
        for (parts) |*q| if (std.mem.eql(u8, q.fstype orelse "", "ntfs")) {
            q.ntfs_bytes = q.size * 2;
        };
        d.partitions = parts;
    }
    p.disks = disks;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "the partition was made smaller"));
    // The whole disk is erased anyway.
    a.partitioning = .auto;
    try std.testing.expect((try build(arena, p, a, test_ids)) == .plan);
}

test "shrinking Windows: the filesystem, then the partition, then the new partition where it ended" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-windows-free.json");
    p.tools = &.{ "ntfsresize", "ntfs-3g.probe" };
    const disks = try arena.dupe(Disk, p.disks);
    for (disks) |*d| {
        const parts = try arena.dupe(Partition, d.partitions);
        for (parts) |*q| if (std.mem.eql(u8, q.name, "nvme0n1p3")) {
            q.start = 239616;
            q.ntfs_bytes = q.size;
            q.ntfs_min = 30 << 30;
        };
        d.partitions = parts;
    }
    p.disks = disks;
    var a = testAnswers("nvme0n1", .@"free-space");
    a.shrink = "nvme0n1p3";
    a.shrink_gib = 60;
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    const probe_at = std.mem.indexOf(u8, out, "ntfs-3g.probe --readwrite /dev/nvme0n1p3").?;
    const dry_at = std.mem.indexOf(u8, out, "ntfsresize --no-action").?;
    const part_at = std.mem.indexOf(u8, out, "sfdisk --wipe never -N 3 /dev/nvme0n1").?;
    const append_at = std.mem.indexOf(u8, out, "sfdisk --append").?;
    try std.testing.expect(probe_at < dry_at and dry_at < part_at and part_at < append_at);
    a.shrink_gib = 500;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "at most"));
}

test "other drives: a blank drive gets a partition, NTFS is only put in fstab" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    const disks = try arena.alloc(Disk, p.disks.len + 2);
    @memcpy(disks[0..p.disks.len], p.disks);
    disks[p.disks.len] = .{ .name = "sdy", .path = "/dev/sdy", .kind = "disk", .size = 8 << 30 };
    const parts = try arena.alloc(Partition, 1);
    parts[0] = .{ .name = "sdz1", .path = "/dev/sdz1", .number = 1, .size = 8 << 30, .fstype = "ntfs", .uuid = "1234ABCD1234ABCD" };
    disks[p.disks.len + 1] = .{ .name = "sdz", .path = "/dev/sdz", .kind = "disk", .size = 8 << 30, .table = "gpt", .partitions = parts };
    p.disks = disks;
    a.mounts = &.{ .{ .device = "/dev/sdy", .at = "/data", .format = true }, .{ .device = "/dev/sdz1", .at = "/mnt/windows" } };
    const plan = (try build(arena, p, a, test_ids)).plan;
    const out = try dryRun(arena, plan);
    try std.testing.expect(contains(out, "wipefs -a /dev/sdy\n"));
    try std.testing.expect(contains(out, "Format /dev/sdy1 for /data (ext4)"));
    try std.testing.expectEqualStrings("/dev/sdy", plan.other_formats[0]);
    // The new data filesystem goes to the first user; the kept NTFS one is not touched.
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target chown dakota /data\n"));
    try std.testing.expect(!contains(out, "chown dakota /mnt/windows"));
    try std.testing.expect(contains(out, "UUID=1234ABCD1234ABCD  /mnt/windows  ntfs3  defaults,noatime,nofail,uid=1000,umask=022  0 0"));
    // Never mounted or unmounted by the install.
    try std.testing.expect(!contains(out, "Mount /mnt/windows") and !contains(out, "Unmount /mnt/windows"));
    try std.testing.expectEqual(@as(usize, 1), plan.mounts.len); // only /data
    // NTFS is not for system directories, and needs nofail.
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/home" }};
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
    a.mounts = &.{.{ .device = "/dev/sdz1", .at = "/mnt/windows", .options = "defaults" }};
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
    // A drive that holds NTFS without a partition table is protected like a partition.
    disks[p.disks.len - 2].fstype = "ntfs";
    a.erase_windows = false;
    a.mounts = &.{.{ .device = "/dev/sdy", .at = "/data", .format = true }};
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
}

test "snapshot layout: btrfs subvolumes, ZFS datasets, and the off switch" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    a.root_fs = .btrfs;
    p.tools = &.{ "mkfs.btrfs", "btrfs" };
    p.kernel_builtin = &.{"BTRFS_FS"};
    var plan = (try build(arena, p, a, test_ids)).plan;
    var out = try dryRun(arena, plan);
    for ([_][]const u8{ "@", "@home", "@log", "@cache", "@snapshots" }) |v|
        try std.testing.expect(contains(out, try std.fmt.allocPrint(arena, "btrfs subvolume create /run/dkrescue-install/btrfs-top/{s}\n", .{v})));
    try std.testing.expect(contains(out, "  /          btrfs  defaults,noatime,subvol=@    0 0"));
    try std.testing.expect(contains(out, "  /var/log  btrfs  defaults,noatime,subvol=@log  0 0"));
    try std.testing.expect(contains(out, "rootflags=subvol=@"));
    try std.testing.expect(!contains(out, "snapshots.toml"));
    try std.testing.expectEqualStrings("subvol=@", plan.root_options.?);
    try std.testing.expectEqual(@as(usize, 5), plan.mounts.len); // /boot and four subvolumes
    try std.testing.expectEqualStrings("/.snapshots", plan.mounts[0].at);
    // Off: the same layout, and the file that says so.
    a.system_snapshots = false;
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "target/etc/dksysconf/snapshots.toml") and contains(out, "@snapshots"));
    // Without the btrfs program, or with another boot loader or filesystem: the plain layout.
    p.tools = &.{"mkfs.btrfs"};
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!contains(out, "subvol") and !contains(out, "snapshots.toml"));
    // ZFS.
    p.zfs = true;
    p.tools = &.{ "zpool", "zfs" };
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "zfs" };
    p.services = svcs;
    a.root_fs = .zfs;
    plan = (try build(arena, p, a, test_ids)).plan;
    out = try dryRun(arena, plan);
    try std.testing.expect(contains(out, "zfs create -o canmount=off -o mountpoint=/var rpool/var\n"));
    try std.testing.expect(contains(out, "zfs create rpool/var/log\n") and contains(out, "zfs create rpool/var/cache\n"));
    try std.testing.expectEqual(@as(usize, 3), plan.datasets.len);
    try std.testing.expect(contains(out, "snapshots.toml"));
}

test "unused boot loaders and the live disc's packages are removed" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    const removed = struct {
        fn f(plan: Plan) []const []const u8 {
            for (plan.steps) |step| switch (step.action) {
                .command => |c| if (c.argv.len > 5 and std.mem.eql(u8, c.argv[2], remove_unused)) return c.argv[5..],
                else => {},
            };
            return &.{};
        }
    }.f;
    var got = removed((try build(arena, p, a, test_ids)).plan);
    for ([_][]const u8{ "rescue-tools", "dkinstaller", "live-initramfs", "grub", "grub-x86_64-efi", "systemd-boot", "cryptsetup-initramfs" }) |n| try std.testing.expect(hasName(got, n));
    try std.testing.expect(!hasName(got, "dklilo") and !hasName(got, "efibootmgr"));
    // An encrypted root keeps its unlock hook, and a package asked for is not removed.
    p.luks = true;
    a.encrypt_passphrase = "correct horse";
    a.packages = &.{"rescue-tools"};
    p.repo = (try probe_mod.findRepo(arena, std.testing.io, "tests/repos/with-sets", "x86_64")).?;
    p.repo.?.keys_trusted = false;
    a.trust_medium_key = true;
    got = removed((try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!hasName(got, "cryptsetup-initramfs") and !hasName(got, "rescue-tools"));
    try std.testing.expect(hasName(got, "dkinstaller") and hasName(got, "grub"));
    try std.testing.expect(!hasName(unusedLoaders(.grub, .uefi), "grub-x86_64-efi"));
    try std.testing.expect(!hasName(unusedLoaders(.grub, .bios), "grub-i386-pc") and hasName(unusedLoaders(.grub, .bios), "dklilo"));
}

test "boot splash and text login entry" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    const plain = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!contains(plain, "fenriros.text"));
    try std.testing.expect(contains(plain, "runs only if all of these exist: /run/dkrescue-install/target/usr/sbin/plymouthd"));
    a.text_login_entry = true;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "no text-boot service"));
    p.text_boot = true;
    try std.testing.expect(contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "nosplash fenriros.text"));
}

test "SELinux: switching the selinux service off is the mode disabled" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    const svcs = try arena.alloc(probe_mod.Service, p.services.len + 1);
    @memcpy(svcs[0..p.services.len], p.services);
    svcs[p.services.len] = .{ .name = "selinux", .enabled = true };
    p.services = svcs;
    var a = svcAnswers();
    a.services_disable = &.{"selinux"};
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "SELINUX=disabled"));
    try std.testing.expect(contains(out, "rm -f /run/dkrescue-install/target/etc/dinit.d/boot.d/selinux"));
    try std.testing.expect(!contains(out, "setfiles"));
    a.selinux = .enforcing;
    const r = try build(arena, p, a, test_ids);
    try std.testing.expect(contains(r.refused, "needs the selinux service"));
}

test "SELinux: label step is conditional and never fatal; mode is written" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.selinux = .enforcing;
    const r = try buildSvc(arena, a);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "setfiles -F -r /run/dkrescue-install/target -e /run/dkrescue-install/target/proc"));
    try std.testing.expect(contains(out, "-e /run/dkrescue-install/target/boot/efi /run/dkrescue-install/target/etc/selinux/targeted/contexts/files/file_contexts /run/dkrescue-install/target"));
    try std.testing.expect(contains(out, "runs only if all of these exist: /run/dkrescue-install/target/etc/selinux/config"));
    try expectSoft(r.plan, "SELinux", 7);
    try std.testing.expect(contains(out, "touch /run/dkrescue-install/target/.autorelabel"));
    // The policy is loaded by the image's selinux service: linked into boot.d, or a warning when the image lacks it.
    try std.testing.expect(contains(out, "ln -sf /usr/lib/dinit.d/selinux /run/dkrescue-install/target/etc/dinit.d/boot.d/selinux"));
    try std.testing.expect(contains(out, "runs only if all of these exist: /run/dkrescue-install/target/etc/selinux/config /run/dkrescue-install/target/etc/selinux/targeted/contexts/files/file_contexts"));
    try std.testing.expect(contains(out, "one of these exists: /run/dkrescue-install/target/usr/lib/dinit.d/selinux /run/dkrescue-install/target/etc/dinit.d/selinux"));
    try std.testing.expect(contains(out, "no selinux service (dinit-services r17 or later)"));
    // Enforcing is fail-safe: a failed or impossible labelling drops to permissive.
    try std.testing.expect(contains(out, "|| { sed -i "));
    try std.testing.expect(contains(out, "SELINUX=permissive"));
    try std.testing.expect(contains(out, "set permissive (enforcing needs labels)"));
    try std.testing.expect(contains(out, "s/^SELINUX=.*/SELINUX=enforcing/"));
    // The log copy comes after the labelling steps, so it holds their warnings.
    try std.testing.expect(std.mem.indexOf(u8, out, "cp /run/dkrescue-install/install.log").? > std.mem.indexOf(u8, out, "touch /run/dkrescue-install/target/.autorelabel").?);
    // The setfiles step is soft; the kernel command line is untouched.
    try std.testing.expect(!contains(out, "selinux=1"));
    // Permissive: labelled the plain way, no fallback to write.
    a.selinux = .permissive;
    const pm = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(pm, "setfiles -F -r"));
    try std.testing.expect(!contains(pm, "|| { sed -i "));
    // Disabled: the mode is written and nothing is labelled.
    a.selinux = .disabled;
    const d = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(d, "SELINUX=disabled"));
    try std.testing.expect(!contains(d, "setfiles"));
    try std.testing.expect(!contains(d, "boot.d/selinux"));
}

test "users: every user is made; only administrators are in wheel; names must differ" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = testAnswers("nvme0n1", .auto);
    a.extra_users = &.{
        .{ .name = "bob", .pw = .{ .hash = "$6$b$bobsecret" } },
        .{ .name = "carol", .pw = .{ .hash = "$6$c$carolsecret" }, .admin = true },
    };
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "-G wheel,video,render,audio,input,cdrom,plugdev,dialout,lp,kvm -s /usr/bin/dksh dakota"));
    try std.testing.expect(contains(out, "-G video,render,audio,input,cdrom,plugdev,dialout,lp,kvm -s /usr/bin/dksh bob"));
    try std.testing.expect(contains(out, "-G wheel,video,render,audio,input,cdrom,plugdev,dialout,lp,kvm -s /usr/bin/dksh carol"));
    try std.testing.expect(contains(out, "chpasswd"));
    // Standard first user.
    a.user_admin = false;
    const std_out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(std_out, "-G video,render,audio,input,cdrom,plugdev,dialout,lp,kvm -s /usr/bin/dksh dakota"));
    // The same name twice, or root, is refused.
    a.extra_users = &.{.{ .name = "dakota", .pw = .{ .hash = "$6$b$x" } }};
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
    a.extra_users = &.{ .{ .name = "bob", .pw = .{ .hash = "$6$b$x" } }, .{ .name = "bob", .pw = .{ .hash = "$6$b$x" } } };
    try std.testing.expect((try build(arena, p, a, test_ids)) == .refused);
}

test "services: enable and disable as the image does; core and unknown are refused" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.services_enable = &.{ "cupsd", "sshd" };
    a.services_disable = &.{ "firewalld", "networkmanager" };
    const out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "ln -sfn /usr/lib/dinit.d/cupsd /run/dkrescue-install/target/etc/dinit.d/boot.d/cupsd"));
    try std.testing.expect(contains(out, "ln -sfn ../sshd /run/dkrescue-install/target/etc/dinit.d/boot.d/sshd"));
    try std.testing.expect(contains(out, "rm -f /run/dkrescue-install/target/etc/dinit.d/boot.d/firewalld"));
    // Already as chosen: no step.
    a.services_enable = &.{"udevd"};
    a.services_disable = &.{};
    try std.testing.expect(!contains(try dryRun(arena, (try buildSvc(arena, a)).plan), "udevd service"));
    a.services_enable = &.{};
    a.services_disable = &.{"udevd"};
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "needed to boot"));
    a.services_disable = &.{"nonesuch"};
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "no such service"));
}

test "seat: the one that is on is recorded and seat-select applies it; both on is refused" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var svcs: std.ArrayList(probe_mod.Service) = .empty;
    try svcs.appendSlice(arena, p.services);
    try svcs.append(arena, .{ .name = "elogind", .enabled = true });
    try svcs.append(arena, .{ .name = "seatd" });
    p.services = svcs.items;
    var a = svcAnswers();
    var out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "/run/dkrescue-install/target/etc/dksysconf/seat"));
    try std.testing.expect(contains(out, "elogind\n"));
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target /usr/libexec/dksysconf/seat-select apply"));
    try std.testing.expect(contains(out, "runs only if all of these exist: /run/dkrescue-install/target/usr/libexec/dksysconf/seat-select"));
    // switched to seatd in the installer
    a.services_enable = &.{"seatd"};
    a.services_disable = &.{"elogind"};
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "seatd\n") and contains(out, "rm -f /run/dkrescue-install/target/etc/dinit.d/boot.d/elogind"));
    // both on
    a.services_disable = &.{};
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "can't both start at boot"));
    // neither (a server): nothing is written
    a.services_enable = &.{};
    a.services_disable = &.{"elogind"};
    try std.testing.expect(!contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "dksysconf/seat"));
}

test "a service with a missing dependency is refused" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.services_enable = &.{"bluetoothd"};
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "needs avahi-daemon"));
}

test "firewall and NTP use the image's own services" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.firewall = false;
    a.ntp = true;
    const out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "rm -f /run/dkrescue-install/target/etc/dinit.d/boot.d/firewalld"));
    try std.testing.expect(contains(out, "boot.d/chronyd"));
    // On the plain fixture (no services) they are refused.
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "no firewalld"));
}

test "ssh: drop-in, host keys, authorized_keys, generated key" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.ssh = .{ .enable = true, .root_login = .no, .password_auth = false, .authorized_keys = &.{"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@host"} };
    var out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "write /run/dkrescue-install/target/etc/ssh/sshd_config.d/10-dkinstall.conf (mode 0644)"));
    try std.testing.expect(contains(out, "| PermitRootLogin no"));
    try std.testing.expect(contains(out, "| PasswordAuthentication no"));
    try std.testing.expect(contains(out, "ssh-keygen -A -f /run/dkrescue-install/target"));
    try std.testing.expect(contains(out, "Include /etc/ssh/sshd_config.d/"));
    try std.testing.expect(contains(out, "write /run/dkrescue-install/target/home/dakota/.ssh/authorized_keys (mode 0600)"));
    try std.testing.expect(contains(out, "| ssh-ed25519 AAAAC3"));
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target chown -R dakota: /home/dakota/.ssh"));
    try std.testing.expect(contains(out, "ln -sfn ../sshd"));
    // Several keys: one line each, and a generated key added after them.
    a.ssh.?.authorized_keys = &.{ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@host", " ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 other@host " };
    a.ssh.?.generate_key = true;
    out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "authorized_keys (2 keys)"));
    try std.testing.expect(contains(out, "| ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@host\n"));
    try std.testing.expect(contains(out, "| ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 other@host\n"));
    try std.testing.expect(contains(out, "Authorize the generated key too"));
    // Keys only and the generated key alone: refused, unless it is backed up too.
    a.ssh.?.authorized_keys = &.{};
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "key_backup"));
    a.ssh.?.key_backup = "/run/live/host/sdb1/keys";
    out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "Back up the generated key pair to /run/live/host/sdb1/keys"));
    try std.testing.expect(contains(out, "/run/live/host/sdb1/keys /run/dkrescue-install/target/home/dakota/.ssh/id_ed25519 dakota@dkrescue-id_ed25519 /run/dkinstall-keys"));
    try std.testing.expect(contains(out, "failure here is a warning"));
    a.ssh.?.key_backup = null;
    a.ssh.?.authorized_keys = &.{};
    a.ssh.?.generate_key = true;
    // Passwords are off here, so the only private key would be locked inside the machine.
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "copied off at the console"));
    a.ssh.?.allow_lockout = true;
    out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "ssh-keygen -t ed25519 -N '' -C dakota@dkrescue -f /run/dkrescue-install/target/home/dakota/.ssh/id_ed25519"));
    try std.testing.expect(contains(out, "cp /run/dkrescue-install/target/home/dakota/.ssh/id_ed25519.pub"));
    // root login values.
    a.ssh.?.root_login = .@"prohibit-password";
    try std.testing.expect(contains(try dryRun(arena, (try buildSvc(arena, a)).plan), "PermitRootLogin prohibit-password"));
}

test "ssh: sshd switched on or off through [services] counts, with an [ssh] section" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.ssh = .{ .password_auth = false };
    a.services_enable = &.{"sshd"};
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "nobody could log in"));
    a.ssh.?.password_auth = true;
    const on = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(on, "ssh-keygen -A -f"));
    a.ssh.?.password_auth = false;
    a.services_enable = &.{};
    a.services_disable = &.{"sshd"};
    const off = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(!contains(off, "ssh-keygen -A -f"));
}

test "ssh: no password and no key is a lockout, refused unless confirmed" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.ssh = .{ .enable = true, .password_auth = false };
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "nobody could log in"));
    a.ssh.?.allow_lockout = true;
    try std.testing.expect((try buildSvc(arena, a)) == .plan);
    // sshd staying off: no lockout to warn about.
    a.ssh = .{ .enable = false, .password_auth = false };
    try std.testing.expect((try buildSvc(arena, a)) == .plan);
    a.ssh = .{ .enable = true, .authorized_keys = &.{"ssh-ed25519 short"} };
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "public key"));
}

test "network: NetworkManager keyfiles, passphrase masked" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.domain = "example.org";
    a.network = .{
        .ifaces = &.{
            .{ .name = "eth0", .kind = .static, .address = "192.168.1.5/24", .gateway = "192.168.1.1" },
            .{ .name = "eth1", .kind = .disabled },
        },
        .dns = &.{ "1.1.1.1", "2606:4700:4700::1111" },
        .search = "example.org",
        .wifi = .{ .ssid = "Home", .psk = "s3cretpassphrase", .hidden = true },
    };
    const r = try buildSvc(arena, a);
    const out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "write /run/dkrescue-install/target/etc/NetworkManager/system-connections/dk-eth0.nmconnection (mode 0600)"));
    try std.testing.expect(contains(out, "| address1=192.168.1.5/24,192.168.1.1"));
    try std.testing.expect(contains(out, "| dns=1.1.1.1;"));
    try std.testing.expect(contains(out, "| dns=2606:4700:4700::1111;"));
    try std.testing.expect(contains(out, "| dns-search=example.org;"));
    try std.testing.expect(contains(out, "| interface-name=eth1"));
    try std.testing.expect(contains(out, "| autoconnect=false"));
    try std.testing.expect(contains(out, "wifi-Home.nmconnection (mode 0600)"));
    try std.testing.expect(contains(out, "(contents hidden)"));
    try std.testing.expect(!contains(out, "s3cretpassphrase"));
    // The file itself has the key.
    var psk = false;
    for (r.plan.steps) |s| switch (s.action) {
        .write_file => |f| if (f.secret and contains(f.contents, "psk=s3cretpassphrase") and contains(f.contents, "hidden=true") and contains(f.contents, "key-mgmt=wpa-psk")) {
            psk = true;
        },
        else => {},
    };
    try std.testing.expect(psk);
    // Hostname and domain agree in /etc/hosts.
    try std.testing.expect(contains(out, "127.0.1.1  dkrescue.example.org dkrescue"));
}

test "network: default DHCP writes nothing; dhcpcd target gets dhcpcd.conf and wpa_supplicant.conf" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.network = .{ .ifaces = &.{.{ .name = "eth0", .kind = .dhcp }} };
    try std.testing.expect(!contains(try dryRun(arena, (try buildSvc(arena, a)).plan), "nmconnection"));
    var p = try loadFixture(arena, "uefi-services.json");
    p.net_stack = .dhcpcd;
    a.network = .{
        .ifaces = &.{ .{ .name = "eth0", .kind = .static, .address = "10.0.0.2/8", .gateway = "10.0.0.1" }, .{ .name = "eth1", .kind = .disabled } },
        .dns = &.{"9.9.9.9"},
        .wifi = .{ .ssid = "Home", .psk = "s3cretpassphrase" },
    };
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "tee -a /run/dkrescue-install/target/etc/dhcpcd.conf"));
    try std.testing.expect(contains(out, "static ip_address=10.0.0.2/8"));
    try std.testing.expect(contains(out, "static routers=10.0.0.1"));
    try std.testing.expect(contains(out, "static domain_name_servers=9.9.9.9"));
    try std.testing.expect(contains(out, "interface eth1\nnoipv4"));
    try std.testing.expect(contains(out, "sh -c 'umask 077 && cat >> \"$1\"' sh /run/dkrescue-install/target/etc/wpa_supplicant/wpa_supplicant.conf   # stdin: (hidden)"));
    try std.testing.expect(!contains(out, "tee -a /run/dkrescue-install/target/etc/wpa_supplicant"));
    try std.testing.expect(!contains(out, "s3cretpassphrase"));
}

test "network: copy the live connection; refuse an unknown one" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.network = .{ .mode = .copy, .copy = "Wired connection 1.nmconnection" };
    const out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "cp -p '/etc/NetworkManager/system-connections/Wired connection 1.nmconnection' /run/dkrescue-install/target/etc/NetworkManager/system-connections/"));
    a.network = .{ .mode = .copy, .copy = "nope" };
    try std.testing.expect(contains((try buildSvc(arena, a)).refused, "no NetworkManager connection"));
}

test "network: manual leaves it unconfigured with the services off; manual-shell opens a shell" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.network = .{ .mode = .manual };
    var out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "Network: left unconfigured; the network services are disabled"));
    try std.testing.expect(contains(out, "rm -f /run/dkrescue-install/target/etc/dinit.d/boot.d/networkmanager"));
    try std.testing.expect(contains(out, "boot.d/wpa_supplicant"));
    try std.testing.expect(!contains(out, "nmconnection"));
    a.network = .{ .mode = .@"manual-shell" };
    a.services_disable = &.{"networkmanager"};
    const r = try buildSvc(arena, a);
    out = try dryRun(arena, r.plan);
    try std.testing.expect(contains(out, "open a shell in the new system"));
    // The installer does not touch the network services in this mode.
    try std.testing.expect(!contains(out, "boot.d/networkmanager"));
    // The shell comes after the system is copied and before the bootloader.
    try std.testing.expect(std.mem.indexOf(u8, out, "open a shell").? > std.mem.indexOf(u8, out, "unsquashfs").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "open a shell").? < std.mem.indexOf(u8, out, "dklilo").?);
    try std.testing.expectEqualStrings("/dev/nvme0n1p3", r.plan.root_dev);
}

test "repository: sets, no sets, none, and a bad package name" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = svcAnswers();
    a.packages = &.{ "curl", "wget" };
    // No repository: refused.
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "no repository"));
    // With sets (data/apks layout, key in keys/).
    p.repo = (try probe_mod.findRepo(arena, std.testing.io, "tests/repos/with-sets", "x86_64")).?;
    try std.testing.expectEqual(@as(usize, 2), p.repo.?.sets.len);
    // The test host does not trust this key: it takes consent.
    p.repo.?.keys_trusted = false;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "trust_medium_key"));
    a.trust_medium_key = true;
    var out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "apk --root /run/dkrescue-install/target --no-network --no-progress --repositories-file /dev/null --repository tests/repos/with-sets/data/apks/x86_64/Packages.adb --keys-dir tests/repos/with-sets/keys add curl wget"));
    // Not kept: the new system gets neither the repository nor its key.
    try std.testing.expect(!contains(out, "/etc/apk/keys"));
    try std.testing.expect(!contains(out, "tee -a /run/dkrescue-install/target/etc/apk/repositories"));
    // apk comes before the bootloader, after the copy.
    try std.testing.expect(std.mem.indexOf(u8, out, "apk --root").? > std.mem.indexOf(u8, out, "unsquashfs").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "apk --root").? < std.mem.indexOf(u8, out, "dklilo").?);
    // Keep the repository: a commented-out line.
    a.keep_repo = true;
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "cp tests/repos/with-sets/keys/fenriros.pub /run/dkrescue-install/target/etc/apk/keys"));
    try std.testing.expect(contains(out, "tee -a /run/dkrescue-install/target/etc/apk/repositories"));
    try std.testing.expect(contains(out, "#/mnt/cdrom/data/apks/x86_64/Packages.adb"));
    // Without sets (apks/ layout, APKINDEX.tar.gz, key next to the packages).
    p.repo = (try probe_mod.findRepo(arena, std.testing.io, "tests/repos/no-sets", "x86_64")).?;
    try std.testing.expectEqual(@as(usize, 0), p.repo.?.sets.len);
    a.keep_repo = false;
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "--repository tests/repos/no-sets/apks/x86_64 --keys-dir tests/repos/no-sets/apks/x86_64 add curl wget"));
    // Nothing chosen: no steps at all.
    a.packages = &.{};
    try std.testing.expect(!contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "apk --root"));
    a.packages = &.{"--root"};
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "invalid package name"));
}

test "repository: an upgrade, and the online source" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    var a = svcAnswers();
    p.repo = (try probe_mod.findRepo(arena, std.testing.io, "tests/repos/no-sets", "x86_64")).?;
    // Only an upgrade, from the medium: no `add`, and the kernel's names are kept, before the initramfs and the boot loader.
    a.upgrade = true;
    a.trust_medium_key = true;
    var out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "--no-network --no-progress --repositories-file /dev/null --repository tests/repos/no-sets/apks/x86_64 --keys-dir tests/repos/no-sets/apks/x86_64 upgrade"));
    try std.testing.expect(!contains(out, "no-sets/apks/x86_64 add "));
    try std.testing.expect(contains(out, "Keep the kernel's file names"));
    try std.testing.expect(std.mem.indexOf(u8, out, " upgrade").? < std.mem.indexOf(u8, out, "Keep the kernel's file names").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "Keep the kernel's file names").? < std.mem.indexOf(u8, out, "dklilo").?);
    // Upgrade, then add.
    a.packages = &.{"curl"};
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(std.mem.indexOf(u8, out, " upgrade").? < std.mem.indexOf(u8, out, " add curl").?);
    // Online: the live repositories and keys, with the network; no medium needed.
    p.repo = null;
    a.online = true;
    out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "apk --root /run/dkrescue-install/target --no-progress --no-cache --repositories-file /etc/apk/repositories --keys-dir /etc/apk/keys upgrade"));
    try std.testing.expect(contains(out, "--keys-dir /etc/apk/keys add curl"));
    // (The removal of unused ZFS is offline on purpose: it only removes.)
    try std.testing.expect(!contains(out, "apk --root /run/dkrescue-install/target --no-network"));
    // Without it, the same answers have no repository to use.
    a.online = false;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "no repository"));
}

test "--repo path: missing directory and a directory with no layout are errors" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    try std.testing.expectError(error.RepoMissing, probe_mod.findRepo(arena, std.testing.io, "tests/repos/does-not-exist", "x86_64"));
    try std.testing.expectError(error.RepoNoLayout, probe_mod.findRepo(arena, std.testing.io, "tests/repos/empty", "x86_64"));
}

test "package sets parse; candidates never include the target disk" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const sets = try probe_mod.parseSets(arena, "# c\nweb | Web | nginx php\nbad\n | x | y\nempty | none |\n");
    try std.testing.expectEqual(@as(usize, 1), sets.len);
    try std.testing.expectEqualStrings("nginx", sets[0].packages[0]);
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    // Unmounted media on the live disk, the data disk and a third one.
    const disks = try arena.dupe(Disk, p.disks);
    for (disks) |*disk| {
        const parts = try arena.dupe(Partition, disk.partitions);
        for (parts) |*part| part.mounted = false;
        disk.partitions = parts;
        if (std.mem.eql(u8, disk.name, "sdd")) disk.fstype = "vfat";
    }
    p.disks = disks;
    const all = try probe_mod.repoCandidates(arena, p, "");
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("/dev/sdc1", all[0].path);
    try std.testing.expectEqualStrings("/dev/sdd", all[1].path);
    // Never the target disk (by name or path), and never the live medium (sdb).
    for ([_][]const u8{ "sdc", "/dev/sdc" }) |target_disk| {
        const c = try probe_mod.repoCandidates(arena, p, target_disk);
        try std.testing.expectEqual(@as(usize, 1), c.len);
        try std.testing.expectEqualStrings("/dev/sdd", c[0].path);
    }
    try std.testing.expectEqualStrings("a label", probe_mod.serviceLabel("#!/bin/sh\n# a label\nx"));
    try std.testing.expectEqualStrings("Hello", probe_mod.serviceLabel("type = process\ndescription = Hello\n"));
    const keys = try probe_mod.findPubFiles(arena, std.testing.io, &.{"tests/keys"});
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("tests/keys/me.pub", keys[0]);
    try std.testing.expectEqual(@as(usize, 1), (try answers_mod.pubKeyLines(arena, try Io.Dir.cwd().readFileAlloc(std.testing.io, keys[0], arena, .limited(4096)))).len);
}

test "post-install commands run in the chroot as soft steps, after configuration and before the bootloader" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.post = &.{ "echo hi > /etc/motd", "ln -s a b" };
    const plan = (try buildSvc(arena, a)).plan;
    try expectSoft(plan, "Post-install command", 2);
    const out = try dryRun(arena, plan);
    try std.testing.expect(contains(out, "chroot /run/dkrescue-install/target /bin/sh -c 'echo hi > /etc/motd'"));
    try std.testing.expect(contains(out, ". Post-install command: ln -s a b"));
    try std.testing.expect(std.mem.indexOf(u8, out, "echo hi").? < std.mem.indexOf(u8, out, "dklilo").?);
}

/// Exactly `count` steps mention `what` in their description, and each only warns on failure.
fn expectSoft(plan: Plan, what: []const u8, count: usize) !void {
    var n: usize = 0;
    for (plan.steps) |s| {
        if (std.mem.indexOf(u8, s.desc, what) == null) continue;
        try std.testing.expect(s.soft);
        n += 1;
    }
    try std.testing.expectEqual(count, n);
}

fn biosGptFixture(arena: Allocator) !Probe {
    var p = try loadFixture(arena, "bios-mbr-fdisk.json");
    const parts = try arena.alloc(Partition, 2);
    parts[0] = p.disks[0].partitions[0];
    parts[1] = .{ .name = "vda2", .path = "/dev/vda2", .number = 2, .size = 2 * MiB };
    const disks = try arena.dupe(Disk, p.disks);
    disks[0].table = "gpt";
    disks[0].partitions = parts;
    p.disks = disks;
    return p;
}

test "the BIOS boot partition is never root, given by either name" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try biosGptFixture(arena);
    var a = testAnswers("vda", .existing);
    a.root = "vda1";
    a.set_bios_boot_type = true;
    for ([_][]const u8{ "vda1", "/dev/vda1" }) |name| {
        a.bios_boot = name;
        const r = try build(arena, p, a, test_ids);
        try std.testing.expect(contains(r.refused, "same partition"));
    }
    a.bios_boot = "vda2";
    const ok = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(ok, "sfdisk --part-type /dev/vda 2 " ++ files.guid_bios_boot));
    // Root already typed as BIOS boot does not count as the BIOS boot partition.
    const parts = try arena.dupe(Partition, p.disks[0].partitions);
    parts[0].parttype = files.guid_bios_boot;
    const disks = try arena.dupe(Disk, p.disks);
    disks[0].partitions = parts;
    p.disks = disks;
    a.bios_boot = null;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "none found"));
}

test "only a small partition without a filesystem is retyped as BIOS boot" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const base = try biosGptFixture(arena);
    var a = testAnswers("vda", .existing);
    a.root = "vda1";
    a.bios_boot = "vda2";
    a.set_bios_boot_type = true;
    const cases = [_]struct { size: u64, fstype: ?[]const u8 }{
        .{ .size = 500 * 1024 * MiB, .fstype = null },
        .{ .size = 2 * MiB, .fstype = "ntfs" },
    };
    for (cases) |c| {
        var p = base;
        const parts = try arena.dupe(Partition, base.disks[0].partitions);
        parts[1].size = c.size;
        parts[1].fstype = c.fstype;
        const disks = try arena.dupe(Disk, base.disks);
        disks[0].partitions = parts;
        p.disks = disks;
        try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "contents are overwritten"));
    }
}

test "systemd-boot on a kept ESP restores its BOOTX64.EFI; with read-only efivars it refuses" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-sata-fdisk.json");
    p.tools = &.{ "bootctl", "gen-systemd-boot" };
    p.paths = &.{"/usr/lib/systemd/boot/efi"};
    var a = testAnswers("sda", .existing);
    a.root = "sda2";
    a.esp = "sda1";
    a.set_esp_type = true;
    a.bootloader = .@"systemd-boot";
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "keeping the ESP's own BOOTX64.EFI"));
    try std.testing.expect(contains(out, "BOOTX64.EFI /run/dkrescue-install/BOOTX64.EFI.kept chroot"));
    p.efivars_rw = false;
    try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "never replaced"));
    a.format_esp = true;
    try std.testing.expect(!contains(try dryRun(arena, (try build(arena, p, a, test_ids)).plan), "BOOTX64.EFI.kept"));
}

test "the keep-file script restores the file even when the command fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const f = try std.fmt.allocPrint(gpa, "{s}/BOOTX64.EFI", .{dir});
    defer gpa.free(f);
    const s = try std.fmt.allocPrint(gpa, "{s}/saved", .{dir});
    defer gpa.free(s);
    try tmp.dir.writeFile(io, .{ .sub_path = "BOOTX64.EFI", .data = "other system" });
    for ([_]u8{ 0, 3 }) |code| {
        const cmd = try std.fmt.allocPrint(gpa, "echo systemd > '{s}'; exit {d}", .{ f, code });
        defer gpa.free(cmd);
        const r = try std.process.run(gpa, io, .{ .argv = &.{ "sh", "-c", keep_file, "sh", f, s, "sh", "-c", cmd } });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
        const now = try tmp.dir.readFileAlloc(io, "BOOTX64.EFI", gpa, .limited(100));
        defer gpa.free(now);
        try std.testing.expectEqualStrings("other system", now);
    }
}

test "a user name that is taken is refused; the live user's name works because it is removed first" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    var names: std.ArrayList([]const u8) = .empty;
    try probe_mod.accountNames(arena, &names, "root:x:0:0::/root:/bin/sh\ndaemon:x:1:1::/:/bin/false\nrescue:x:1000:1000::/home/rescue:/bin/sh\nwheel:x:10:\n");
    p.accounts = names.items;
    var a = testAnswers("nvme0n1", .auto);
    for ([_][]const u8{ "root", "daemon", "wheel" }) |name| {
        a.user = name;
        try std.testing.expect(contains((try build(arena, p, a, test_ids)).refused, "already taken"));
    }
    a.user = "rescue";
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    const del = std.mem.indexOf(u8, out, "userdel -R /run/dkrescue-install/target -r rescue").?;
    const add = std.mem.indexOf(u8, out, "/usr/bin/dksh rescue").?;
    try std.testing.expect(del < add);
    p.live_user = "";
    a.user = "dakota";
    const none = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!contains(none, "userdel") and !contains(none, "--autologin"));
}

test "greetd cleanup: initial_session and nullok go; /etc/issue and the rest stay" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cfg = try std.fmt.allocPrint(arena, "{s}/config.toml", .{dir});
    const issue = try std.fmt.allocPrint(arena, "{s}/issue", .{dir});
    const pam = try std.fmt.allocPrint(arena, "{s}/greetd", .{dir});
    const run = struct {
        fn f(al: Allocator, argv: []const []const u8) !void {
            const r = try std.process.run(al, std.testing.io, .{ .argv = argv });
            try std.testing.expect(r.term.success());
        }
    }.f;
    const read = struct {
        fn f(al: Allocator, path: []const u8) ![]u8 {
            return Io.Dir.cwd().readFileAlloc(std.testing.io, path, al, .limited(4096));
        }
    }.f;
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[terminal]\nvt = 1\n\n[initial_session]\ncommand = \"dkde\"\nuser = \"live\"\n\n[default_session]\ncommand = \"greet\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "issue", .data = "Log in as live with no password\n" });
    try run(arena, &.{ "sh", "-c", greetd_cleanup, "sh", cfg });
    try std.testing.expectEqualStrings("[terminal]\nvt = 1\n\n[default_session]\ncommand = \"greet\"\n", try read(arena, cfg));
    try std.testing.expectEqualStrings("Log in as live with no password\n", try read(arena, issue));
    // The section last in the file; and without one, nothing changes.
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "[terminal]\nvt = 1\n[initial_session]\nuser = \"live\"\n" });
    try run(arena, &.{ "sh", "-c", greetd_cleanup, "sh", cfg });
    try std.testing.expectEqualStrings("[terminal]\nvt = 1\n", try read(arena, cfg));
    try tmp.dir.writeFile(io, .{ .sub_path = "issue", .data = "mine\n" });
    try run(arena, &.{ "sh", "-c", greetd_cleanup, "sh", cfg });
    try std.testing.expectEqualStrings("mine\n", try read(arena, issue));

    try tmp.dir.writeFile(io, .{ .sub_path = "greetd", .data = "# nullok stays in a comment nullok\nauth required pam_unix.so nullok try_first_pass\nauth required pam_unix.so nullok_secure\npassword required pam_unix.so sha512 nullok\n" });
    try run(arena, &.{ "sed", "-i", pam_no_nullok, pam });
    try std.testing.expectEqualStrings("# nullok stays in a comment nullok\nauth required pam_unix.so try_first_pass\nauth required pam_unix.so\npassword required pam_unix.so sha512\n", try read(arena, pam));

    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    const out = try dryRun(arena, (try build(arena, p, testAnswers("nvme0n1", .auto), test_ids)).plan);
    try std.testing.expect(contains(out, "target/etc/greetd/config.toml"));
    for ((try build(arena, p, testAnswers("nvme0n1", .auto), test_ids)).plan.steps) |s| {
        if (std.mem.indexOf(u8, s.desc, "graphical") != null) try std.testing.expect(!s.soft);
    }
}

test "network steps only warn; [ssh] on an image without sshd is refused before anything is written" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.network = .{ .ifaces = &.{.{ .name = "eth0", .kind = .static, .address = "10.0.0.2/8" }} };
    const r = try buildSvc(arena, a);
    var seen: usize = 0;
    for (r.plan.steps) |s| {
        if (std.mem.indexOf(u8, s.desc, "NetworkManager") == null) continue;
        seen += 1;
        try std.testing.expect(s.soft);
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
    // The loader the machine can always start is never soft.
    for (r.plan.steps) |s| if (std.mem.eql(u8, s.desc, "Install dklilo as the removable-media loader")) try std.testing.expect(!s.soft);
    const plain = try loadFixture(arena, "uefi-nvme-blank.json");
    var b = svcAnswers();
    b.ssh = .{ .root_login = .no };
    try std.testing.expect(contains((try build(arena, plain, b, test_ids)).refused, "no sshd"));
}

test "DNS and the search domain reach a WiFi connection, with or without wired interfaces" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    a.network = .{ .dns = &.{ "9.9.9.9", "2620:fe::fe" }, .search = "lab.test", .wifi = .{ .ssid = "Home", .psk = "password123" } };
    var found = false;
    for ((try build(arena, p, a, test_ids)).plan.steps) |s| switch (s.action) {
        .write_file => |f| if (f.secret) {
            found = contains(f.contents, "[ipv4]\nmethod=auto\ndns=9.9.9.9;\ndns-search=lab.test;\n") and
                contains(f.contents, "[ipv6]\nmethod=auto\ndns=2620:fe::fe;\ndns-search=lab.test;\n");
        },
        else => {},
    };
    try std.testing.expect(found);
    p.net_stack = .dhcpcd;
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(contains(out, "interface wlan0\nstatic domain_name_servers=9.9.9.9 2620:fe::fe\nstatic domain_search=lab.test\n"));
}

test "static IPv6: no DNS under a disabled IPv4; an IPv4 server turns IPv4 on" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var a = svcAnswers();
    a.network = .{ .ifaces = &.{.{ .name = "eth0", .kind = .static, .address = "2001:db8::5/64" }}, .search = "lab.test" };
    var out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "| [ipv4]\n    | method=disabled\n    | \n"));
    a.network.?.dns = &.{"9.9.9.9"};
    out = try dryRun(arena, (try buildSvc(arena, a)).plan);
    try std.testing.expect(contains(out, "| [ipv4]\n    | method=auto\n    | dns=9.9.9.9;\n"));
    try std.testing.expect(!contains(out, "method=disabled"));
}

test "keyfile values keep leading spaces, and a byte-list lookalike SSID stays itself" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const t = try wifiKeyfile(arena, " x", "u", .{ .ssid = " x", .psk = "  password1" }, &.{}, null);
    try std.testing.expect(contains(t, "id=\\sx\n") and contains(t, "ssid=\\sx\n") and contains(t, "psk=\\s\\spassword1\n"));
    try std.testing.expectEqualStrings("49;59;50;59;", try keyfileSsid(arena, "1;2;"));
    try std.testing.expectEqualStrings("a;b", try keyfileSsid(arena, "a;b"));
}

test "a repository the screens mounted is unmounted even when no packages were chosen" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    p.repo = (try probe_mod.findRepo(arena, std.testing.io, "tests/repos/no-sets", "x86_64")).?;
    p.repo.?.mounted_dev = "/dev/sr1";
    const out = try dryRun(arena, (try build(arena, p, svcAnswers(), test_ids)).plan);
    try std.testing.expect(contains(out, "umount tests/repos/no-sets\n"));
}

test "free space beside Windows: one partition added, the ESP shared, nothing else touched" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-windows-free.json");
    var a = testAnswers("nvme0n1", .@"free-space");
    a.erase_windows = false;
    a.replace_windows_boot_code = false;
    for ([_]bl_mod.Bootloader{ .grub, .dklilo }) |loader| {
        a.bootloader = loader;
        const r = try build(arena, p, a, test_ids);
        const out = try dryRun(arena, r.plan);
        // Number 4 is the lowest one free; the space between Windows and its recovery partition.
        try std.testing.expect(contains(out, "sfdisk --append --wipe never --wipe-partitions always /dev/nvme0n1 <<'EOF'"));
        try std.testing.expect(contains(out, "/dev/nvme0n1p4 : start=251897856, size=246786048, type="));
        try std.testing.expect(contains(out, "mkfs.ext4 -F -U 11111111-2222-3333-4444-555555555555 /dev/nvme0n1p4"));
        try std.testing.expect(std.mem.indexOf(u8, out, "sfdisk --dump /dev/nvme0n1").? < std.mem.indexOf(u8, out, "sfdisk --append").?);
        try std.testing.expect(!contains(out, "wipefs"));
        try std.testing.expect(!contains(out, "mkfs.vfat"));
        try std.testing.expect(!contains(out, "--part-type"));
        // Windows keeps its fallback loader, so only a boot entry is added, and it must work.
        try std.testing.expect(!contains(out, "--removable"));
        for (r.plan.steps) |s| if (std.mem.indexOf(u8, s.desc, "UEFI boot entry") != null) try std.testing.expect(!s.soft);
        try std.testing.expectEqual(loader == .dklilo, contains(out, "\nother = windows") or contains(out, "other = windows"));
        try std.testing.expectEqual(@as(usize, 0), r.plan.windows_lost.len);
        try std.testing.expect(r.plan.windows_kept.len > 0);
    }

    // GRUB can't add the entry Windows's ESP needs without efibootmgr: said before anything runs.
    a.bootloader = .grub;
    var q = p;
    q.tools = &.{ "grub-install", "update-grub" };
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, q, a, test_ids)).refused, "efibootmgr") != null);
    // Windows's 100 MiB ESP is too small for systemd-boot's kernels.
    a.bootloader = .@"systemd-boot";
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, p, a, test_ids)).refused, "too small for systemd-boot") != null);
    a.bootloader = .grub;
    // BIOS, no room, and a partition choice are all refused.
    var bios = a;
    bios.firmware = .bios;
    bios.bootloader = .dklilo;
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, p, bios, test_ids)).refused, "UEFI only") != null);
    var chosen = a;
    chosen.root = "nvme0n1p3";
    try std.testing.expect((try build(arena, p, chosen, test_ids)) == .refused);
    const disks = try arena.dupe(Disk, p.disks);
    disks[0].free = .{ .start = 251897856, .sectors = 2048, .sector_size = 512 };
    var full = p;
    full.disks = disks;
    try std.testing.expect(std.mem.indexOf(u8, (try build(arena, full, a, test_ids)).refused, "Shrink a partition first") != null);
}

test "the user is made with /proc mounted, and the default files are checked" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    const out = try dryRun(arena, (try build(arena, p, testAnswers("nvme0n1", .auto), test_ids)).plan);
    const mount = std.mem.indexOf(u8, out, "mount -t proc proc /run/dkrescue-install/target/proc\n").?;
    const useradd = std.mem.indexOf(u8, out, "useradd -R").?;
    const umount = std.mem.indexOfPos(u8, out, useradd, "umount /run/dkrescue-install/target/proc\n").?;
    try std.testing.expect(mount < useradd and useradd < umount);
    // chpasswd too: under SELinux it labels the new /etc/shadow through the target's /proc.
    try std.testing.expect(mount < std.mem.indexOf(u8, out, "Set the root password").?);
    try std.testing.expect(contains(out, "/run/dkrescue-install/target/etc/skel /run/dkrescue-install/target/home/"));
}

test "SELinux: the copy is labelled before the users are made, when the live system runs SELinux" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-services.json");
    var a = svcAnswers();
    const out = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    const early = std.mem.indexOf(u8, out, "SELinux: label the copied system before the users are made").?;
    const root_pw = std.mem.indexOf(u8, out, "Set the root password").?;
    try std.testing.expect(early < root_pw);
    const proc = std.mem.indexOf(u8, out, "mount -t proc proc /run/dkrescue-install/target/proc\n").?;
    try std.testing.expect(early < proc and proc < root_pw);
    try std.testing.expect(contains(out, "/sys/fs/selinux/enforce"));
    // The final label step is still there, for the files made after the early one.
    try std.testing.expect(std.mem.lastIndexOf(u8, out, "setfiles").? > root_pw);
    a.selinux = .disabled;
    const off = try dryRun(arena, (try build(arena, p, a, test_ids)).plan);
    try std.testing.expect(!contains(off, "setfiles"));
}
