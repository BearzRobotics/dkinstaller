//! Command line entry point (SPEC.md 7): the screens, `--dry-run`, and the
//! install itself (milestone I2).

const std = @import("std");
const Io = std.Io;
const dk = @import("dkinstall");

const usage =
    \\dkrescue-install - install the system from the live disc onto a disk
    \\
    \\usage: dkrescue-install [--ascii] [--repo PATH]
    \\       dkrescue-install --dry-run [--answers FILE] [--probe FILE] [--repo PATH]
    \\       dkrescue-install --answers FILE [--repo PATH]
    \\       dkrescue-install --answers FILE --yes-really-erase DISK
    \\       dkrescue-install --auto [--answers FILE] [--cmdline FILE] [--repo PATH]
    \\       dkrescue-install --chroot-run CMD
    \\       dkrescue-install -h | --help
    \\
    \\modes, in the order above: the interactive installer; print the plan only; install
    \\with answers from a file (summary and typed confirmation still shown); install with
    \\no screens at all (tests); unattended autoinstall; run a command in the new system.
    \\
    \\An install ERASES the chosen disk (or the partitions chosen). It runs only as root,
    \\only from the live disc, and the plan is shown and must be confirmed first. Use
    \\--dry-run to see what would happen; nothing is written then.
    \\
    \\options:
    \\  --dry-run          print the plan instead of running it; needs no root. Cannot be
    \\                     combined with --chroot-run or --yes-really-erase
    \\  --answers FILE     take every answer from FILE (TOML, see docs/AUTOINSTALL.md)
    \\                     instead of the screens; the summary and its typed confirmation
    \\                     are still shown
    \\  --yes-really-erase DISK
    \\                     with --answers: no screens and no confirmation, for tests; DISK
    \\                     must be the disk named in FILE (else exit 2)
    \\  --auto             autoinstall: does nothing (exit 0) unless the kernel command
    \\                     line has dkinstall.auto=1. Finds the answers file
    \\                     (--answers, dkinstall.answers=PATH, <live medium>/install/
    \\                     answers.toml, dkinstall.toml on a mounted or mountable medium),
    \\                     checks the safety gates (the file's [install] confirm_erase
    \\                     must name the disk the plan erases; the target is not the live
    \\                     medium) and installs with no screens. If anything is missing
    \\                     or wrong it says why, erases nothing and starts the screens
    \\  --cmdline FILE     with --auto: read the kernel command line from FILE, not
    \\                     /proc/cmdline (tests)
    \\  --repo PATH        package repository medium (a mount point holding apks/<arch>/
    \\                     or data/apks/<arch>/ with an index) for extra packages; without
    \\                     it /mnt/cdrom, /mnt/repo, /media/cdrom, /run/live/medium-repo
    \\                     and /run/live/medium are tried
    \\  --probe FILE       use a recorded probe fixture (tests/probes/*.json) instead of
    \\                     looking at this machine; only with --dry-run
    \\  --chroot-run CMD   run CMD with sh in the new system mounted at the install target
    \\                     (/run/dkrescue-install/target; /proc /sys /dev /run bound in,
    \\                     unbound afterwards); for tests and repairs: the same helper as
    \\                     the install's shell. Root only; exit 1 if nothing is mounted
    \\  --ascii            draw boxes with ASCII characters instead of line-drawing ones
    \\  -h, --help         show this text and exit 0
    \\
    \\files: /run/dkrescue-install/install.log (the log; copied to
    \\       /var/log/fenriros-install.log on the new system)
    \\
    \\exit status: 0 done (or --auto with no dkinstall.auto=1, or --dry-run printed);
    \\  1 failure (not root, refused plan, missing program, failed step, bad answers file);
    \\  2 bad usage; 130 the user quit at a screen or declined the confirmation
    \\
    \\examples:
    \\  dkrescue-install --dry-run                    show the plan for this machine
    \\  dkrescue-install --answers my.toml --dry-run  check an answers file, change nothing
    \\  dkrescue-install --auto --cmdline tests/auto/cmdline-auto --dry-run \\
    \\      --answers tests/auto/example.toml --probe tests/probes/uefi-services.json
    \\
    \\See docs/AUTOINSTALL.md for the answers file and the unattended install.
    \\
;

const auto_fallback = "Starting the normal installer; nothing was erased.\n";

/// Why the answers' time zone can't be used, or null.
fn zoneRefusal(arena: std.mem.Allocator, io: Io, zone: []const u8) ?[]const u8 {
    if (dk.probe.zoneUsable(arena, io, dk.probe.imageRoot(io), zone)) return null;
    return std.fmt.allocPrint(arena, "there is no time zone {s} in the system image", .{zone}) catch "no such time zone in the system image";
}

/// Prints the unattended install's progress to standard output.
const Plain = struct {
    out: *Io.Writer,
    total: usize,

    fn onStart(ctx: ?*anyopaque, index: usize, step: dk.plan.Step, text: []const u8) void {
        const self: *Plain = @ptrCast(@alignCast(ctx.?));
        self.out.print("[{d}/{d}] ", .{ index + 1, self.total }) catch {};
        dk.term.writeClean(self.out, step.desc) catch {};
        self.out.writeAll("\n$ ") catch {};
        dk.term.writeClean(self.out, text) catch {};
        self.out.writeAll("\n") catch {};
        self.out.flush() catch {};
    }

    fn onLine(ctx: ?*anyopaque, line: []const u8) void {
        const self: *Plain = @ptrCast(@alignCast(ctx.?));
        self.out.writeAll("    ") catch {};
        dk.term.writeClean(self.out, line) catch {};
        self.out.writeAll("\n") catch {};
        self.out.flush() catch {};
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var err_buf: [1024]u8 = undefined;
    var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);
    const err = &err_w.interface;
    defer err.flush() catch {};

    var dry_run = false;
    var ascii = false;
    var answers_path: ?[]const u8 = null;
    var probe_path: ?[]const u8 = null;
    var erase_disk: ?[]const u8 = null;
    var repo_path: ?[]const u8 = null;
    var chroot_cmd: ?[]const u8 = null;
    var auto_mode = false;
    var cmdline_path: []const u8 = "/proc/cmdline";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var help_buf: [1024]u8 = undefined;
            var help_w: Io.File.Writer = .init(.stdout(), io, &help_buf);
            try help_w.interface.writeAll(usage);
            try help_w.interface.flush();
            return 0;
        } else if (std.mem.eql(u8, arg, "--ascii")) {
            ascii = true;
        } else if (std.mem.eql(u8, arg, "--auto")) {
            auto_mode = true;
        } else if (std.mem.eql(u8, arg, "--answers") or std.mem.eql(u8, arg, "--probe") or std.mem.eql(u8, arg, "--repo") or std.mem.eql(u8, arg, "--cmdline") or std.mem.eql(u8, arg, "--chroot-run") or std.mem.eql(u8, arg, "--yes-really-erase")) {
            i += 1;
            if (i >= args.len) {
                try err.print("{s} needs a value\n{s}", .{ arg, usage });
                return 2;
            }
            if (std.mem.eql(u8, arg, "--answers")) {
                answers_path = args[i];
            } else if (std.mem.eql(u8, arg, "--probe")) {
                probe_path = args[i];
            } else if (std.mem.eql(u8, arg, "--cmdline")) {
                cmdline_path = args[i];
            } else if (std.mem.eql(u8, arg, "--chroot-run")) {
                chroot_cmd = args[i];
            } else if (std.mem.eql(u8, arg, "--repo")) {
                repo_path = args[i];
            } else erase_disk = args[i];
        } else {
            try err.print("unknown argument: {s}\n{s}", .{ arg, usage });
            return 2;
        }
    }
    const executing = !dry_run;
    if (dry_run and chroot_cmd != null) {
        try err.print("--chroot-run runs its command; it can't be combined with --dry-run\n", .{});
        return 2;
    }
    if (executing and probe_path != null) {
        try err.print("--probe is for --dry-run only: a recorded probe is never combined with execution\n", .{});
        return 2;
    }
    if (erase_disk != null and answers_path == null) {
        try err.print("--yes-really-erase needs --answers\n", .{});
        return 2;
    }
    if (erase_disk != null and dry_run) {
        try err.print("--yes-really-erase is for a real install; with --dry-run nothing is erased\n", .{});
        return 2;
    }
    if (executing and std.os.linux.geteuid() != 0) {
        try err.print("dkrescue-install must run as root\n", .{});
        return 1;
    }

    if (chroot_cmd) |cmd| {
        if (std.os.linux.geteuid() != 0) {
            try err.print("--chroot-run must run as root\n", .{});
            return 1;
        }
        if (!dk.execute.isMountPoint(arena, io, dk.plan.target)) {
            try err.print("--chroot-run: nothing is mounted at {s}\n", .{dk.plan.target});
            return 1;
        }
        if (dk.execute.chrootRun(init.gpa, io, &.{ "/bin/sh", "-c", cmd })) |why| {
            try err.print("{s}\n", .{why});
            return 1;
        }
        return 0;
    }

    // Autoinstall: the kernel flag, then the answers file. The gates come after the probe.
    var auto_flag = false;
    var mounted_for_answers = false;
    if (auto_mode) {
        const cmdline = dk.probe.readStreaming(arena, io, cmdline_path, 64 * 1024) catch "";
        const cl = dk.auto.parseCmdline(cmdline);
        auto_flag = cl.auto;
        if (!cl.auto) {
            try err.print("autoinstall: {s}; nothing to do\n", .{dk.auto.Gate.no_flag.message()});
            return 0;
        }
        const explicit = answers_path orelse cl.answers;
        var found = try dk.auto.discover(arena, io, .{ .explicit = explicit });
        if (found == null and explicit == null) {
            found = try mountAndDiscover(arena, io, err);
            mounted_for_answers = found != null;
        }
        if (found) |f| {
            try err.print("autoinstall: answers file {s}\n", .{f.path});
            try err.flush();
            answers_path = f.path;
        } else {
            try err.print("autoinstall: no answers file ({s}); starting the normal installer\n", .{if (explicit) |e| e else "looked at the live medium and removable media"});
            // `--answers` that names no file must not be read below.
            answers_path = null;
        }
    }

    // Answers (from a file; otherwise from the screens, below)
    var file_answers: ?dk.answers.Answers = null;
    if (answers_path) |ans_path| read: {
        const ans_text = Io.Dir.cwd().readFileAlloc(io, ans_path, arena, .limited(1 << 20)) catch |e| {
            try err.print("can't read {s}: {s}\n", .{ ans_path, @errorName(e) });
            if (!auto_mode) return 1;
            try err.writeAll(auto_fallback);
            // Let go of a medium mounted to read the file, so the screens see its disk as free.
            if (mounted_for_answers) _ = std.process.run(arena, io, .{ .argv = &.{ "umount", dk.auto.mount_point } }) catch {};
            answers_path = null;
            erase_disk = null;
            break :read;
        };
        var diag: dk.answers.Diag = .{};
        file_answers = dk.answers.parse(arena, ans_text, &diag) catch {
            if (diag.line != 0)
                try err.print("{s}:{d}: {s}\n", .{ ans_path, diag.line, diag.message })
            else
                try err.print("{s}: {s}\n", .{ ans_path, diag.message });
            if (!auto_mode) return 1;
            try err.writeAll(auto_fallback);
            // Let go of a medium mounted to read the file, so the screens see its disk as free.
            if (mounted_for_answers) _ = std.process.run(arena, io, .{ .argv = &.{ "umount", dk.auto.mount_point } }) catch {};
            answers_path = null;
            erase_disk = null;
            break :read;
        };
        if (erase_disk) |d| if (!std.mem.eql(u8, d, file_answers.?.disk)) {
            try err.print("--yes-really-erase {s} does not match the disk in {s} ({s})\n", .{ d, ans_path, file_answers.?.disk });
            return 2;
        };
    }

    // Unattended encryption: the passphrase is made here and kept only encrypted to the given key. A failure leaves
    // both fields empty, and the plan refuses.
    if (file_answers) |*fa| if (fa.encrypt_public_key) |key| {
        var random: [dk.answers.passphrase_entropy]u8 = undefined;
        io.random(&random);
        const passphrase = try dk.answers.generatePassphrase(arena, &random);
        const blob = if (dry_run) "(a dry run does not run age)\n" else dk.execute.ageEncrypt(arena, io, key, passphrase);
        if (blob) |b| {
            fa.encrypt_passphrase = passphrase;
            fa.encrypted_passphrase = b;
        }
    };

    // Probe
    var probe: dk.probe.Probe = if (probe_path) |pp| blk: {
        const t = Io.Dir.cwd().readFileAlloc(io, pp, arena, .limited(8 << 20)) catch |e| {
            try err.print("can't read {s}: {s}\n", .{ pp, @errorName(e) });
            return 1;
        };
        break :blk dk.probe.fromFixture(arena, t) catch |e| {
            try err.print("bad probe fixture {s}: {s}\n", .{ pp, @errorName(e) });
            return 1;
        };
    } else dk.probe.live(arena, io) catch |e| {
        try err.print("can't probe this machine: {s}\n", .{@errorName(e)});
        return 1;
    };

    // A repository medium: --repo must be usable; otherwise whatever is mounted.
    if (dk.probe.findRepo(arena, io, repo_path, dk.probe.repoArch())) |r| {
        probe.repo = r;
    } else |e| {
        try err.print("--repo {s}: {s}\n", .{ repo_path orelse "", switch (e) {
            error.RepoMissing => "no such directory",
            error.RepoNoLayout => "no apks/<arch>/ (or data/apks/<arch>/) with Packages.adb or APKINDEX.tar.gz in it",
            error.OutOfMemory => "out of memory",
        } });
        return 1;
    }

    var entropy: [dk.files.ids_entropy]u8 = undefined;
    io.random(&entropy);
    const ids = try dk.files.idsFromBytes(arena, &entropy);

    // Autoinstall gates: all must hold, and the answers must give a plan, else the normal screens.
    if (auto_mode and file_answers != null) gate: {
        var link: ?[]const u8 = null;
        if (file_answers.?.confirm_erase) |c| if (std.mem.startsWith(u8, c, "/dev/disk/by-")) {
            if (Io.Dir.cwd().realPathFileAlloc(io, c, arena)) |t| link = t else |_| {}
        };
        const why: []const u8 = switch (dk.auto.check(probe, auto_flag, file_answers.?, link)) {
            .ok => |disk| ok: {
                var resolved = file_answers.?;
                resolved.disk = disk.name;
                if (probe_path == null and executing) {
                    if (zoneRefusal(arena, io, resolved.timezone)) |w| break :ok w;
                }
                switch (try dk.plan.build(arena, probe, resolved, ids)) {
                    .refused => |w| break :ok w,
                    .plan => {},
                }
                file_answers = resolved;
                erase_disk = disk.name;
                try err.print("autoinstall: erasing /dev/{s} as the answers file confirms\n", .{disk.name});
                try err.flush();
                break :gate;
            },
            .refused => |g| g.message(),
        };
        try err.print("autoinstall REFUSED: {s}.\n" ++ auto_fallback, .{why});
        // Let go of a medium mounted to read the file, so the screens see its disk as free.
        if (mounted_for_answers and probe_path == null) {
            const u = std.process.run(arena, io, .{ .argv = &.{ "umount", dk.auto.mount_point } }) catch null;
            if (u != null and u.?.term.success()) {
                const repo = probe.repo;
                if (dk.probe.live(arena, io)) |fresh| {
                    probe = fresh;
                    probe.repo = repo;
                } else |_| {}
            }
        }
        file_answers = null;
        answers_path = null;
        erase_disk = null;
    } else if (probe_path == null and executing) if (file_answers) |fa| {
        if (zoneRefusal(arena, io, fa.timezone)) |why| {
            try err.print("refused: {s}\n", .{why});
            return 1;
        }
    };

    var missing: std.ArrayList([]const u8) = .empty;
    for (dk.plan.required_programs) |prog| {
        if (!onPath(io, prog)) try missing.append(arena, prog);
    }

    // The terminal is opened only when there is a screen to show.
    var terminal: dk.term.Terminal = undefined;
    var have_term = false;
    defer if (have_term) terminal.deinit();
    var ui: dk.ui.Ui = undefined;
    var have_ui = false;
    defer if (have_ui) ui.screen.deinit(init.gpa);

    // --yes-really-erase names one disk; nothing else may be formatted without a confirmation.
    if (erase_disk != null) if (file_answers) |fa| if (probe.findDisk(fa.disk)) |d| if (dk.auto.formatsElsewhere(d, fa)) {
        try err.print("refused: {s}\n", .{dk.auto.Gate.other_disk_format.message()});
        return 1;
    };

    var run_answers: ?dk.answers.Answers = file_answers;
    const plan: dk.plan.Plan = if (file_answers) |answers| blk: {
        const result = try dk.plan.build(arena, probe, answers, ids);
        const plan = switch (result) {
            .plan => |p| p,
            .refused => |why| {
                try err.print("refused: {s}\n", .{why});
                return 1;
            },
        };
        // No screen will show it when the answers file confirms the install.
        if (erase_disk != null and plan.windows_kept.len > 0) {
            for (dk.windows.keep_advice) |line| try err.print("{s}\n", .{line});
            try err.flush();
        }
        if (executing and erase_disk == null) {
            // Before the confirmation, not after it (SPEC.md 5.1).
            var lacking = false;
            for (plan.programs) |prog| if (!onPath(io, prog)) {
                try err.print("missing program: {s}\n", .{prog});
                lacking = true;
            };
            if (lacking) return 1;
            const disk = probe.findDisk(answers.disk).?;
            try openTerminal(&terminal, &ui, init.gpa, arena, io, ascii);
            have_term = true;
            have_ui = true;
            if (!try dk.ui.confirmPlan(&ui, disk, plan)) return 130;
        }
        break :blk plan;
    } else blk: {
        const env: dk.ui.Env = .{
            .is_root = probe_path != null or std.os.linux.geteuid() == 0,
            .missing = missing.items,
            .dry_run = dry_run,
            .ids = ids,
            .cfdisk = onPath(io, "cfdisk"),
        };
        try openTerminal(&terminal, &ui, init.gpa, arena, io, ascii);
        have_term = true;
        have_ui = true;
        const outcome = dk.ui.run(&ui, probe, env);
        const done = (outcome catch |e| switch (e) {
            error.Quit => return 130,
            else => return e,
        }) orelse return 130;
        run_answers = done.answers;
        break :blk done.plan;
    };

    // The answers are parsed and the plan built: let go of the medium read for them,
    // so it isn't left mounted (and its directory left behind) during and after the install.
    if (mounted_for_answers) {
        // A copy beside the answers file, where it can be read without starting the new system.
        if (!dry_run) if (run_answers) |ra| if (ra.encrypted_passphrase) |blob| {
            const path = try std.fmt.allocPrint(arena, "{s}/disk-passphrase-{s}.age", .{ dk.auto.mount_point, ra.hostname });
            const rw = std.process.run(arena, io, .{ .argv = &.{ "mount", "-o", "remount,rw", dk.auto.mount_point } }) catch null;
            const saved = rw != null and rw.?.term.success() and if (Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = blob })) |_| true else |_| false;
            try err.print("{s}\n", .{if (saved) "autoinstall: the encrypted passphrase is beside the answers file" else "warning: the encrypted passphrase could not be saved beside the answers file"});
            try err.flush();
        };
        _ = std.process.run(arena, io, .{ .argv = &.{ "umount", dk.auto.mount_point } }) catch {};
        Io.Dir.cwd().deleteDir(io, dk.auto.mount_point) catch {};
        mounted_for_answers = false;
    }

    if (dry_run) {
        if (have_term) {
            terminal.deinit();
            have_term = false;
        }
        for (plan.programs) |prog| {
            if (!onPath(io, prog)) try err.print("warning: {s} not found in PATH directories\n", .{prog});
        }
        var out_buf: [4096]u8 = undefined;
        var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
        var text: Io.Writer.Allocating = .init(arena);
        try plan.writeDryRun(&text.writer);
        try dk.term.writeClean(&out_w.interface, text.written());
        try out_w.interface.flush();
        return 0;
    }

    // SPEC.md 5.1: every program the plan runs must exist before anything is written.
    var absent: std.ArrayList([]const u8) = .empty;
    for (plan.programs) |prog| {
        if (!onPath(io, prog)) try absent.append(arena, prog);
    }
    if (absent.items.len > 0) {
        if (have_term) {
            terminal.deinit();
            have_term = false;
        }
        for (absent.items) |prog| try err.print("missing program: {s}\n", .{prog});
        return 1;
    }
    if (!isLiveDisc(io)) {
        if (have_term) {
            terminal.deinit();
            have_term = false;
        }
        try err.print("not running from the live disc ({s} missing): installing from an installed system isn't supported\n", .{dk.plan.rootfs_sfs});
        return 1;
    }

    const info = try dk.execute.describeRun(arena, probe, run_answers.?);
    if (have_term) {
        const end = dk.ui.install(&ui, io, plan, info, probe.net_stack) catch |e| {
            terminal.deinit();
            have_term = false;
            try err.print("install error: {s}; log: {s}\n", .{ @errorName(e), dk.execute.log_path });
            return 1;
        };
        terminal.deinit();
        have_term = false;
        if (end != .quit) try showEncryptedPassphrase(io, run_answers.?);
        switch (end) {
            .reboot => {
                var child = std.process.spawn(io, .{ .argv = &.{"reboot"} }) catch return 0;
                _ = child.wait(io) catch {};
                return 0;
            },
            .live => return 0,
            .quit => return 1,
        }
    }

    // Unattended.
    var out_buf: [4096]u8 = undefined;
    var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
    var plain: Plain = .{ .out = &out_w.interface, .total = plan.steps.len };
    var runner = dk.execute.Runner.init(init.gpa, io, dk.execute.log_path, .{
        .ctx = &plain,
        .on_start = Plain.onStart,
        .on_line = Plain.onLine,
    }) catch |e| {
        try err.print("can't open the log {s}: {s}\n", .{ dk.execute.log_path, @errorName(e) });
        return 1;
    };
    defer runner.deinit();
    runner.header(info);
    switch (try runner.run(plan.steps)) {
        .ok => {
            for (runner.warnings.items) |w| {
                try out_w.interface.print("warning: {s}: {s}\n", .{ w.desc, w.reason });
                for (w.tail) |l| {
                    try out_w.interface.writeAll("    ");
                    try dk.term.writeClean(&out_w.interface, l);
                    try out_w.interface.writeAll("\n");
                }
            }
            try out_w.interface.print("Installation complete.\n", .{});
            try out_w.interface.flush();
            try showEncryptedPassphrase(io, run_answers.?);
            if (auto_mode) {
                const what: []const []const u8 = switch (run_answers.?.when_done) {
                    .reboot => &.{"reboot"},
                    .poweroff => &.{"poweroff"},
                    .shell => &.{"/bin/sh"},
                };
                try out_w.interface.print("autoinstall: {s}\n", .{what[0]});
                try out_w.interface.flush();
                if (std.process.spawn(io, .{ .argv = what })) |c| {
                    var ch = c;
                    _ = ch.wait(io) catch {};
                } else |_| {}
            }
            return 0;
        },
        .failed => |f| {
            runner.cleanup();
            try err.print("\nstep {d} failed: {s}\n$ {s}\n{s}\n", .{ f.index + 1, f.desc, f.text, f.reason });
            for (f.tail) |l| {
                try err.writeAll("    ");
                try dk.term.writeClean(err, l);
                try err.writeAll("\n");
            }
            try err.print("log: {s}\n", .{dk.execute.log_path});
            if (auto_mode) {
                try err.print("autoinstall failed. A shell follows; the log is {s}. Type exit to leave it.\n", .{dk.execute.log_path});
                try err.flush();
                if (std.process.spawn(io, .{ .argv = &.{"/bin/sh"} })) |c| {
                    var ch = c;
                    _ = ch.wait(io) catch {};
                } else |_| {}
            }
            return 1;
        },
    }
}

/// The encrypted passphrase on the console (or serial line): safe to show, only the key's owner can read it.
fn showEncryptedPassphrase(io: Io, a: dk.answers.Answers) !void {
    const blob = a.encrypted_passphrase orelse return;
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .init(.stdout(), io, &buf);
    try w.interface.print(
        \\
        \\The disk passphrase, encrypted to your SSH key (also in /boot/disk-passphrase.age):
        \\{s}
        \\Read it with:  age -d -i ~/.ssh/id_ed25519 disk-passphrase.age
        \\Then change it (cryptsetup luksChangeKey) and delete the file.
        \\
    , .{blob});
    try w.interface.flush();
}

/// Mounts each candidate medium read-only (never anything already mounted, the
/// live medium or a loop/ram device), looks for `dkinstall.toml` at its root,
/// and leaves the first that has it mounted so the file stays readable.
fn mountAndDiscover(arena: std.mem.Allocator, io: Io, err: *Io.Writer) !?dk.auto.Found {
    const p = dk.probe.live(arena, io) catch return null;
    const cands = try dk.probe.repoCandidates(arena, p, "");
    Io.Dir.cwd().createDirPath(io, dk.auto.mount_point) catch {};
    for (cands) |c| {
        const argv = try dk.probe.mediumMountArgv(arena, c.fstype, dk.auto.mountOptions(c.fstype), c.path, dk.auto.mount_point);
        const r = std.process.run(arena, io, .{ .argv = argv }) catch continue;
        if (!r.term.success()) continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dk.auto.mount_point, dk.auto.removable_file });
        Io.Dir.cwd().access(io, path, .{}) catch {
            _ = std.process.run(arena, io, .{ .argv = &.{ "umount", dk.auto.mount_point } }) catch {};
            continue;
        };
        try err.print("autoinstall: found {s} on {s}\n", .{ dk.auto.removable_file, c.path });
        try err.flush();
        return .{ .path = path, .source = .mounted_medium };
    }
    return null;
}

fn openTerminal(terminal: *dk.term.Terminal, ui: *dk.ui.Ui, gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, ascii: bool) !void {
    terminal.init(io) catch |e| {
        std.debug.print("the screens need a terminal: {s}\n", .{@errorName(e)});
        return error.NoTerminal;
    };
    const sz = terminal.size();
    ui.* = .{
        .gpa = gpa,
        .arena = arena,
        .screen = try dk.term.Screen.init(gpa, sz.w, sz.h, ascii),
        .terminal = terminal,
        .io = io,
    };
}

fn isLiveDisc(io: Io) bool {
    Io.Dir.accessAbsolute(io, dk.plan.rootfs_sfs, .{}) catch return false;
    return true;
}

fn onPath(io: Io, prog: []const u8) bool {
    const dirs = [_][]const u8{ "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" };
    var buf: [256]u8 = undefined;
    for (dirs) |d| {
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, prog }) catch continue;
        Io.Dir.accessAbsolute(io, p, .{}) catch continue;
        return true;
    }
    return false;
}
