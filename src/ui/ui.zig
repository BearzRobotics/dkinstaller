//! The screens (SPEC.md 5.1-5.5): widgets on top of `term`, and the flow
//! that fills in `Answers` and ends at the typed confirmation.
//! Esc goes back one screen at any point; nothing is written here.
//!
//! The UI talks only to `probe`, `answers`, `plan` and `files`. Keys come
//! from the real terminal or from a script, so the flow is testable.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const term = @import("term.zig");
const probe_mod = @import("../probe.zig");
const answers_mod = @import("../answers.zig");
const shrink_mod = @import("../shrink.zig");
const plan_mod = @import("../plan.zig");
const files = @import("../files.zig");
const fs_mod = @import("../fs.zig");
const mounts_mod = @import("../mounts.zig");
const bl_mod = @import("../bootloader.zig");
const auto_mod = @import("../auto.zig");
const windows = @import("../windows.zig");
const execute = @import("../execute.zig");

const Key = term.Key;
const Attr = term.Attr;
const Disk = probe_mod.Disk;
const Partition = probe_mod.Partition;
const Probe = probe_mod.Probe;

const normal: Attr = .{};
const bold: Attr = .{ .bold = true };
const selected: Attr = .{ .reverse = true };
const dim: Attr = .{ .fg = .black, .bold = true };
const danger: Attr = .{ .fg = .red, .bold = true };
const good: Attr = .{ .fg = .green, .bold = true };
const warn: Attr = .{ .fg = .yellow, .bold = true };

/// Where keys come from, and where the picture goes.
pub const Ui = struct {
    gpa: Allocator,
    /// Lives as long as the install session; every string is allocated here.
    arena: Allocator,
    screen: term.Screen,
    terminal: ?*term.Terminal = null,
    /// Scripted keys, for tests. Used when `terminal` is null.
    script: []const Key = &.{},
    script_i: usize = 0,
    /// For the few things the screens run themselves (mounting a repository).
    io: ?Io = null,

    fn key(self: *Ui) !Key {
        try self.present();
        if (self.terminal) |t| {
            const k = try t.readKey();
            if (k == .ctrl_c) return error.Quit;
            return k;
        }
        if (self.script_i >= self.script.len) return error.ScriptEnded;
        const k = self.script[self.script_i];
        self.script_i += 1;
        if (k == .ctrl_c) return error.Quit;
        return k;
    }

    /// Drops keys typed while nothing was reading them.
    fn discardTyped(self: *Ui) void {
        if (self.terminal) |t| t.discardInput();
    }

    fn present(self: *Ui) !void {
        if (self.terminal) |t| try self.screen.render(t.writer());
    }

    fn fmt(self: *Ui, comptime f: []const u8, args: anytype) []u8 {
        return std.fmt.allocPrint(self.arena, f, args) catch @panic("out of memory");
    }

    /// Clears the screen and draws the frame: title bar, box, hints.
    fn frame(self: *Ui, title: []const u8, hint: []const u8) Rect {
        const s = &self.screen;
        s.clear();
        // A terminal smaller than this is drawn as if it were this big (and clipped).
        const w: i32 = @max(s.w, 20);
        const h: i32 = @max(s.h, 10);
        s.fill(0, 0, w, 1, selected);
        _ = s.text(1, 0, "dkrescue-install", selected, @intCast(w - 2));
        s.box(1, 1, w - 2, h - 3, title, normal);
        _ = s.text(1, h - 1, hint, dim, @intCast(w - 2));
        return .{ .x = 3, .y = 2, .w = w - 6, .h = h - 5 };
    }
};

const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

// --------------------------------------------------------------- helpers

/// "238.5 GiB", "512 MiB".
pub fn fmtSize(arena: Allocator, bytes: u64) []const u8 {
    const gib: f64 = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
    if (gib >= 1.0) return std.fmt.allocPrint(arena, "{d:.1} GiB", .{gib}) catch "?";
    return std.fmt.allocPrint(arena, "{d} MiB", .{bytes / (1024 * 1024)}) catch "?";
}

fn transportName(t: ?[]const u8) []const u8 {
    const s = t orelse return "";
    if (std.mem.eql(u8, s, "nvme")) return "NVMe";
    if (std.mem.eql(u8, s, "sata")) return "SATA";
    if (std.mem.eql(u8, s, "usb")) return "USB";
    return s;
}

/// What's on a disk, e.g. `NTFS "Windows", ext4 "home"`; null if empty.
pub fn describeContents(arena: Allocator, d: Disk) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (d.partitions) |p| {
        if (out.items.len > 0) out.appendSlice(arena, ", ") catch {};
        const fs = p.fstype orelse "partition";
        const piece = if (p.label) |l|
            std.fmt.allocPrint(arena, "{s} \"{s}\"", .{ fs, l }) catch fs
        else
            fs;
        out.appendSlice(arena, piece) catch {};
    }
    if (out.items.len == 0) {
        if (d.fstype) |fs| return std.fmt.allocPrint(arena, "{s}", .{fs}) catch null;
        if (d.table) |t| return std.fmt.allocPrint(arena, "empty {s} partition table", .{t}) catch null;
        return null;
    }
    return out.items;
}

/// Splits `s` into lines of at most `width` columns, on spaces.
fn wrap(arena: Allocator, s: []const u8, width: usize) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |para| {
        var start: usize = 0;
        while (para.len - start > width) {
            var cut = start + width;
            while (cut > start and para[cut] != ' ') cut -= 1;
            if (cut == start) {
                cut = start + width;
                // Not in the middle of a character.
                while (cut > start + 1 and (para[cut] & 0xC0) == 0x80) cut -= 1;
            }
            try lines.append(arena, std.mem.trimEnd(u8, para[start..cut], " "));
            start = cut;
            while (start < para.len and para[start] == ' ') start += 1;
        }
        try lines.append(arena, para[start..]);
    }
    return lines.items;
}

// --------------------------------------------------------------- widgets

/// One row of a menu.
pub const Item = struct {
    label: []const u8,
    /// Shown after the label, or on a second line when `sub` is set.
    detail: []const u8 = "",
    sub: ?[]const u8 = null,
    sub_attr: Attr = dim,
    enabled: bool = true,
    /// Drawn in red: something is wrong with this choice.
    bad: bool = false,
};

/// A list to choose from. Returns the index, or null for Esc.
pub fn menu(ui: *Ui, title: []const u8, intro: []const u8, items: []const Item, start: usize) !?usize {
    return actIndex(try menuEx(ui, title, intro, items, start, .{}));
}

/// What a menu was left with: Enter on a row, Space on a row (tick lists), or one of `MenuOpts.keys`.
pub const MenuAct = union(enum) { pick: usize, tick: usize, key: u21 };

pub const MenuOpts = struct {
    /// Space picks the highlighted item too (as `.tick`).
    space_picks: bool = false,
    /// The first row in view, kept between calls.
    keep_top: ?*usize = null,
    /// The highlighted row when the menu is left.
    cur_out: ?*usize = null,
    /// The footer, when it is not the usual one.
    hint: ?[]const u8 = null,
    /// Letters that leave the menu (`.key`), such as `f` for the file browser.
    keys: []const u21 = &.{},
};

fn actIndex(act: ?MenuAct) ?usize {
    return switch (act orelse return null) {
        .pick, .tick => |i| i,
        .key => null,
    };
}

/// `menu` for tick lists: Space picks the highlighted item as well as Enter. The caller shows the list again after
/// each tick; `top` (the first row in view) is kept between calls, so a long list stays where it was and the
/// highlighted row doesn't jump.
pub fn tickMenu(ui: *Ui, title: []const u8, intro: []const u8, items: []const Item, start: usize, top: *usize) !?usize {
    return actIndex(try menuEx(ui, title, intro, items, start, .{ .space_picks = true, .keep_top = top }));
}

pub fn menuEx(ui: *Ui, title: []const u8, intro: []const u8, items: []const Item, start: usize, opts: MenuOpts) !?MenuAct {
    const space_picks = opts.space_picks;
    const keep_top = opts.keep_top;
    var cur: usize = start;
    if (cur >= items.len or !items[cur].enabled) {
        cur = 0;
        while (cur < items.len and !items[cur].enabled) cur += 1;
    }
    var top: usize = if (keep_top) |t| t.* else 0;
    defer if (keep_top) |t| {
        t.* = top;
    };
    defer if (opts.cur_out) |c| {
        c.* = cur;
    };
    while (true) {
        const r = ui.frame(title, opts.hint orelse if (space_picks) "Up/Down: move   Space: tick   Enter: choose   Esc: back" else "Up/Down: move   Enter: choose   Esc: back");
        var y = r.y;
        const intro_lines = try wrap(ui.arena, intro, @intCast(r.w));
        for (intro_lines) |l| {
            _ = ui.screen.text(r.x, y, l, normal, @intCast(r.w));
            y += 1;
        }
        if (intro_lines.len > 0) y += 1;
        const avail: usize = @intCast(@max(1, r.y + r.h - y));
        // Second lines are wrapped, so an item may take several rows.
        const subs = try ui.arena.alloc([]const []const u8, items.len);
        for (items, subs) |it, *s| s.* = if (it.sub) |t| try wrap(ui.arena, t, @intCast(@max(1, r.w - 4))) else &.{};
        // Keep the selection in view.
        if (cur < top) top = cur;
        while (top < cur and cur < items.len) {
            var used: usize = 0;
            for (subs[top .. cur + 1]) |s| used += 1 + s.len;
            if (used <= avail) break;
            top += 1;
        }
        var i = top;
        while (i < items.len) : (i += 1) {
            const it = items[i];
            const rows: i32 = @intCast(1 + subs[i].len);
            if (y + rows > r.y + r.h) break;
            const is_cur = i == cur;
            var a = if (it.bad) danger else if (it.enabled) normal else dim;
            if (is_cur) {
                a = if (it.bad) danger else selected;
                a.reverse = true;
            }
            ui.screen.fill(r.x, y, r.w, 1, a);
            const n = ui.screen.text(r.x + 1, y, it.label, a, @intCast(r.w - 2));
            if (it.detail.len > 0) {
                _ = ui.screen.text(r.x + 3 + @as(i32, @intCast(n)), y, it.detail, a, @intCast(@max(0, r.w - 4 - @as(i32, @intCast(n)))));
            }
            for (subs[i], 1..) |part, n_sub| {
                var sa = it.sub_attr;
                if (is_cur) sa.reverse = true;
                const sy = y + @as(i32, @intCast(n_sub));
                ui.screen.fill(r.x, sy, r.w, 1, if (is_cur) selected else normal);
                _ = ui.screen.text(r.x + 3, sy, part, sa, @intCast(r.w - 4));
            }
            y += rows;
        }
        if (top > 0) _ = ui.screen.text(r.x + r.w - 1, r.y, "^", dim, 1);
        if (i < items.len) _ = ui.screen.text(r.x + r.w - 1, r.y + r.h - 1, "v", dim, 1);

        switch (try ui.key()) {
            .up => {
                var j = cur;
                while (j > 0) {
                    j -= 1;
                    if (items[j].enabled) {
                        cur = j;
                        break;
                    }
                }
            },
            .down => {
                var j = cur + 1;
                while (j < items.len) : (j += 1) {
                    if (items[j].enabled) {
                        cur = j;
                        break;
                    }
                }
            },
            // `cur` is past the end when nothing can be chosen (no usable disk).
            .enter => if (cur < items.len and items[cur].enabled) return .{ .pick = cur },
            .esc => return null,
            .char => |c| {
                if (space_picks and c == ' ' and cur < items.len and items[cur].enabled) return .{ .tick = cur };
                if (std.mem.indexOfScalar(u21, opts.keys, c) != null) return .{ .key = c };
            },
            else => {},
        }
    }
}

/// Text field options.
pub const InputOpts = struct {
    /// Shown as `*`, and kept off the screen.
    secret: bool = false,
    /// Returns an error message if `s` isn't acceptable.
    validate: ?*const fn ([]const u8) ?[]const u8 = null,
    /// Enter is only accepted when the text equals this.
    expect: ?[]const u8 = null,
    mismatch: []const u8 = "That doesn't match.",
    /// Reference text under the field, not wrapped; Up and Down scroll it.
    below: []const []const u8 = &.{},
};

/// A one-line text field. Returns the text, or null for Esc.
pub fn input(ui: *Ui, title: []const u8, intro: []const u8, initial: []const u8, opts: InputOpts) !?[]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(ui.arena, initial);
    var pos: usize = buf.items.len;
    var err_msg: ?[]const u8 = null;
    var top: usize = 0;
    while (true) {
        const r = ui.frame(title, if (opts.below.len > 0) "Enter: accept   Up/Down: scroll list   Esc: back" else "Enter: accept   Esc: back");
        var y = r.y;
        for (try wrap(ui.arena, intro, @intCast(r.w))) |l| {
            _ = ui.screen.text(r.x, y, l, normal, @intCast(r.w));
            y += 1;
        }
        y += 1;
        ui.screen.fill(r.x, y, r.w, 1, selected);
        const shown = if (opts.secret) blk: {
            const stars = try ui.arena.alloc(u8, buf.items.len);
            @memset(stars, '*');
            break :blk stars;
        } else buf.items;
        const view_w: usize = @intCast(r.w - 2);
        // Scrolling and the cursor count characters, not bytes (a secret shows a `*` per byte).
        const col = term.columns(shown[0..pos]);
        const off = if (col >= view_w) col - view_w + 1 else 0;
        _ = ui.screen.text(r.x + 1, y, shown[term.byteAtColumn(shown, off)..], selected, view_w);
        ui.screen.cursor = .{ .x = @intCast(r.x + 1 + @as(i32, @intCast(col - off))), .y = @intCast(y) };
        if (err_msg) |m| _ = ui.screen.text(r.x, y + 2, m, danger, @intCast(r.w));
        const first = y + 4;
        const room: usize = @intCast(@max(0, r.y + r.h - first));
        const last_top = opts.below.len -| room;
        top = @min(top, last_top);
        for (opts.below[top..@min(opts.below.len, top + room)], 0..) |l, i| {
            _ = ui.screen.text(r.x, first + @as(i32, @intCast(i)), l, normal, @intCast(r.w));
        }

        switch (try ui.key()) {
            .up => top -|= 1,
            .down => top = @min(top + 1, last_top),
            .char => |c| {
                if (c < 0x20 or c > 0x10ffff) continue;
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &tmp) catch continue;
                try buf.insertSlice(ui.arena, pos, tmp[0..n]);
                pos += n;
                err_msg = null;
            },
            .backspace => if (pos > 0) {
                var p = pos - 1;
                while (p > 0 and (buf.items[p] & 0xC0) == 0x80) p -= 1;
                buf.replaceRange(ui.arena, p, pos - p, &.{}) catch {};
                pos = p;
                err_msg = null;
            },
            .delete => if (pos < buf.items.len) {
                var e = pos + 1;
                while (e < buf.items.len and (buf.items[e] & 0xC0) == 0x80) e += 1;
                buf.replaceRange(ui.arena, pos, e - pos, &.{}) catch {};
            },
            .left => if (pos > 0) {
                pos -= 1;
                while (pos > 0 and (buf.items[pos] & 0xC0) == 0x80) pos -= 1;
            },
            .right => if (pos < buf.items.len) {
                pos += 1;
                while (pos < buf.items.len and (buf.items[pos] & 0xC0) == 0x80) pos += 1;
            },
            .home => pos = 0,
            .end => pos = buf.items.len,
            .enter => {
                if (opts.expect) |want| {
                    if (!std.mem.eql(u8, buf.items, want)) {
                        err_msg = opts.mismatch;
                        continue;
                    }
                }
                if (opts.validate) |v| if (v(buf.items)) |m| {
                    err_msg = m;
                    continue;
                };
                return buf.items;
            },
            .esc => return null,
            else => {},
        }
    }
}

/// A message that waits for Enter (returns true) or Esc (returns false).
pub fn message(ui: *Ui, title: []const u8, lines: []const []const u8, attr: Attr, hint: []const u8) !bool {
    while (true) {
        const r = ui.frame(title, hint);
        var y = r.y;
        for (lines) |para| {
            for (try wrap(ui.arena, para, @intCast(r.w))) |l| {
                if (y >= r.y + r.h) break;
                _ = ui.screen.text(r.x, y, l, attr, @intCast(r.w));
                y += 1;
            }
        }
        switch (try ui.key()) {
            .enter => return true,
            .esc => return false,
            else => {},
        }
    }
}

/// One line of a scrollable view.
pub const Line = struct { text: []const u8, attr: Attr = normal };

/// A scrollable view. Enter returns true, Esc false.
pub fn viewer(ui: *Ui, title: []const u8, all: []const Line, hint: []const u8) !bool {
    var top: usize = 0;
    while (true) {
        const r = ui.frame(title, hint);
        const rows: usize = @intCast(r.h);
        // Long lines are wrapped, never cut: warnings and commands must be readable in full.
        var wrapped: std.ArrayList(Line) = .empty;
        for (all) |l| {
            for (try wrap(ui.arena, l.text, @intCast(@max(1, r.w - 1)))) |part| try wrapped.append(ui.arena, .{ .text = part, .attr = l.attr });
        }
        const lines = wrapped.items;
        const max_top = if (lines.len > rows) lines.len - rows else 0;
        if (top > max_top) top = max_top;
        for (lines[top..], 0..) |l, i| {
            if (i >= rows) break;
            _ = ui.screen.text(r.x, r.y + @as(i32, @intCast(i)), l.text, l.attr, @intCast(r.w - 1));
        }
        if (top > 0) _ = ui.screen.text(r.x + r.w - 1, r.y, "^", dim, 1);
        if (top < max_top) _ = ui.screen.text(r.x + r.w - 1, r.y + r.h - 1, "v", dim, 1);
        switch (try ui.key()) {
            .up => if (top > 0) {
                top -= 1;
            },
            .down => if (top < max_top) {
                top += 1;
            },
            .page_up => top -|= rows - 1,
            .page_down => top = @min(max_top, top + rows - 1),
            .home => top = 0,
            .end => top = max_top,
            .enter => return true,
            .esc => return false,
            else => {},
        }
    }
}

/// One entry of a folder in the file browser.
pub const BrowseEntry = struct {
    name: []const u8,
    dir: bool,
    /// A key file (`*.pub`, `authorized_keys`): listed before the other files, in bold.
    key: bool = false,
};

/// At most this many entries of one folder are listed (dkconsole's browser has the same bound).
const browse_max = 5000;

/// The entries of `dir` for the browser: folders, then key files, then the other files, each by name with case
/// ignored. Hidden entries are in the list; `browseMatches` hides them. A link is a folder when it leads to one.
pub fn listDirectory(arena: Allocator, io: Io, dir: []const u8) Allocator.Error![]BrowseEntry {
    var out: std.ArrayList(BrowseEntry) = .empty;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (out.items.len >= browse_max) break;
        const name = try arena.dupe(u8, e.name);
        const is_dir = switch (e.kind) {
            .directory => true,
            .sym_link, .unknown => blk: {
                const st = Io.Dir.cwd().statFile(io, try joinPath(arena, dir, name), .{}) catch break :blk false;
                break :blk st.kind == .directory;
            },
            else => false,
        };
        const key = !is_dir and (std.mem.endsWith(u8, name, ".pub") or std.mem.eql(u8, name, "authorized_keys"));
        try out.append(arena, .{ .name = name, .dir = is_dir, .key = key });
    }
    sortEntries(out.items);
    return out.items;
}

pub fn sortEntries(entries: []BrowseEntry) void {
    std.mem.sort(BrowseEntry, entries, {}, struct {
        fn rank(e: BrowseEntry) u2 {
            return if (e.dir) 0 else if (e.key) 1 else 2;
        }
        fn lt(_: void, a: BrowseEntry, b: BrowseEntry) bool {
            if (rank(a) != rank(b)) return rank(a) < rank(b);
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lt);
}

/// What the browser shows for `filter`, as dkconsole does: a part of the name, case ignored; hidden entries only
/// when the filter starts with a dot.
pub fn browseMatches(name: []const u8, filter: []const u8) bool {
    if (name.len > 0 and name[0] == '.' and (filter.len == 0 or filter[0] != '.')) return false;
    if (filter.len == 0) return true;
    if (name.len < filter.len) return false;
    for (0..name.len - filter.len + 1) |i| if (std.ascii.eqlIgnoreCase(name[i..][0..filter.len], filter)) return true;
    return false;
}

/// The folder above `dir` ("/" stays "/").
pub fn parentDir(dir: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, dir, "/");
    const i = std.mem.lastIndexOfScalar(u8, t, '/') orelse return "/";
    return if (i == 0) "/" else t[0..i];
}

pub fn joinPath(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ dir, sep, name });
}

/// Where the browser starts: the stick a Ventoy-booted .iso is on, else mounted media, else /.
fn browseStart(io: Io) []const u8 {
    for ([_][]const u8{ "/run/live/host", "/media", "/run/media" }) |d| {
        const st = Io.Dir.cwd().statFile(io, d, .{}) catch continue;
        if (st.kind == .directory) return d;
    }
    return "/";
}

/// A file browser, as dkconsole's `f`: typing narrows the list, Up/Down move, Enter or Right opens a folder,
/// Left (or Backspace with nothing typed) goes up, Enter on a file takes it, Esc goes back. With `folder` set it
/// chooses a folder: the first row is the folder shown. Returns the path, or null for Esc.
pub fn browse(ui: *Ui, title: []const u8, start: []const u8, folder: bool) !?[]const u8 {
    const io = ui.io orelse return null;
    var dir: []const u8 = try ui.arena.dupe(u8, start);
    var entries = try listDirectory(ui.arena, io, dir);
    var filter: std.ArrayList(u8) = .empty;
    // Start on the first thing in the folder, not on the way out of it.
    var cur: usize = if (!folder and !std.mem.eql(u8, dir, "/")) 1 else 0;
    var top: usize = 0;
    while (true) {
        // The rows: this folder (choosing a folder), the way up, then what matches the filter.
        var rows: std.ArrayList(BrowseEntry) = .empty;
        if (folder) try rows.append(ui.arena, .{ .name = "./   (use this folder)", .dir = true });
        if (!std.mem.eql(u8, dir, "/")) try rows.append(ui.arena, .{ .name = "..", .dir = true });
        const fixed = rows.items.len;
        // Choosing a folder, files are not offered (as in dkconsole).
        for (entries) |e| if ((e.dir or !folder) and browseMatches(e.name, filter.items)) try rows.append(ui.arena, e);
        if (cur >= rows.items.len) cur = rows.items.len -| 1;

        const r = ui.frame(title, if (folder) "type: search   Up/Down: move   Right: open   Left: up   Enter: use   Esc: back" else "type: search   Up/Down: move   Right: open   Left: up   Enter: open/take   Esc: back");
        _ = ui.screen.text(r.x, r.y, ui.fmt("Search: {s}_", .{filter.items}), normal, @intCast(r.w));
        // A long path shows its end.
        const w: usize = @intCast(r.w);
        _ = ui.screen.text(r.x, r.y + 1, if (dir.len > w) dir[dir.len - w ..] else dir, bold, @intCast(r.w));
        const list_y = r.y + 3;
        const avail: usize = @intCast(@max(1, r.y + r.h - 1 - list_y));
        if (cur < top) top = cur;
        if (cur >= top + avail) top = cur + 1 - avail;
        for (rows.items[top..@min(rows.items.len, top + avail)], top..) |e, i| {
            const y = list_y + @as(i32, @intCast(i - top));
            var a = if (e.key) bold else normal;
            if (i == cur) a = selected;
            ui.screen.fill(r.x, y, r.w, 1, if (i == cur) selected else normal);
            _ = ui.screen.text(r.x + 1, y, if (e.dir and i >= fixed) ui.fmt("{s}/", .{e.name}) else e.name, a, @intCast(r.w - 2));
        }
        if (rows.items.len == fixed) _ = ui.screen.text(r.x + 1, list_y + @as(i32, @intCast(fixed)), "nothing matches", dim, @intCast(r.w - 2));
        _ = ui.screen.text(r.x, r.y + r.h - 1, ui.fmt("{d} shown", .{rows.items.len - fixed}), dim, @intCast(r.w));

        const k = try ui.key();
        const here: ?BrowseEntry = if (cur < rows.items.len) rows.items[cur] else null;
        const is_self = folder and cur == 0;
        const is_up = here != null and cur < fixed and !is_self;
        switch (k) {
            .up => cur -|= 1,
            .down => cur = @min(cur + 1, rows.items.len -| 1),
            .page_up => cur -|= avail,
            .page_down => cur = @min(cur + avail, rows.items.len -| 1),
            .home => cur = 0,
            .end => cur = rows.items.len -| 1,
            .esc => return null,
            .left => {
                dir = parentDir(dir);
                entries = try listDirectory(ui.arena, io, dir);
                filter.clearRetainingCapacity();
                cur = 0;
                top = 0;
            },
            .backspace => if (filter.items.len > 0) {
                var n = filter.items.len - 1;
                while (n > 0 and (filter.items[n] & 0xC0) == 0x80) n -= 1;
                filter.shrinkRetainingCapacity(n);
                cur = 0;
            } else {
                dir = parentDir(dir);
                entries = try listDirectory(ui.arena, io, dir);
                cur = 0;
                top = 0;
            },
            .right, .enter => {
                const e = here orelse continue;
                if (is_self) {
                    if (k == .enter) return dir;
                    continue;
                }
                if (is_up or e.dir) {
                    dir = if (is_up) parentDir(dir) else try joinPath(ui.arena, dir, e.name);
                    entries = try listDirectory(ui.arena, io, dir);
                    filter.clearRetainingCapacity();
                    // Start on the first thing in the folder, not on the way out of it.
                    cur = if (!std.mem.eql(u8, dir, "/") and !folder) 1 else 0;
                    top = 0;
                    continue;
                }
                if (k == .enter and !folder) return try joinPath(ui.arena, dir, e.name);
            },
            .char => |c| {
                if (c < 0x20 or c > 0x10ffff) continue;
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &tmp) catch continue;
                try filter.appendSlice(ui.arena, tmp[0..n]);
                cur = fixed;
            },
            else => {},
        }
    }
}

// ------------------------------------------------------------------ flow

/// Facts about the environment the installer was started in.
pub const Env = struct {
    is_root: bool,
    /// Programs from `plan.required_programs` that can't be found.
    missing: []const []const u8 = &.{},
    /// Dry run: missing programs are only a warning.
    dry_run: bool,
    ids: files.Ids,
    /// `cfdisk` is on this machine (5.3.2); without it the choice is greyed out.
    cfdisk: bool = false,
};

/// What the user decided.
pub const Done = struct {
    answers: answers_mod.Answers,
    plan: plan_mod.Plan,
};

/// One line of a `form`.
pub const Field = struct {
    label: []const u8,
    /// A tick box (`checked`) instead of a text field.
    check: bool = false,
    /// Shown as `*`, and kept off the screen.
    secret: bool = false,
    /// What the field holds (set again, in the arena, when the form is left).
    text: []const u8 = "",
    checked: bool = false,
    validate: ?*const fn ([]const u8) ?[]const u8 = null,
    /// Must equal the text of the field with this index.
    same_as: ?usize = null,
    mismatch: []const u8 = "That doesn't match.",
};

/// Several fields on one screen. Tab, Down and Enter go to the next field, Up and Shift-Tab to the previous,
/// Space ticks a box. Enter on the last text field (nothing but boxes after it) accepts the form: every field is
/// checked, and the first wrong one is shown. Returns false for Esc; what was typed stays in `fields`.
pub fn form(ui: *Ui, title: []const u8, intro: []const u8, fields: []Field, extra_error: ?[]const u8) !bool {
    const bufs = try ui.arena.alloc(std.ArrayList(u8), fields.len);
    for (bufs, fields) |*b, f| {
        b.* = .empty;
        try b.appendSlice(ui.arena, f.text);
    }
    var pos = try ui.arena.alloc(usize, fields.len);
    for (pos, bufs) |*q, b| q.* = b.items.len;
    var cur: usize = 0;
    var err_msg: ?[]const u8 = extra_error;
    var label_w: usize = 0;
    for (fields) |f| label_w = @max(label_w, term.columns(f.label));
    while (true) {
        const f = &fields[cur];
        const r = ui.frame(title, "Tab/Enter: next field   Up: previous   Space: tick   Esc: back");
        var y = r.y;
        for (try wrap(ui.arena, intro, @intCast(r.w))) |l| {
            _ = ui.screen.text(r.x, y, l, normal, @intCast(r.w));
            y += 1;
        }
        y += 1;
        const box_x = r.x + @as(i32, @intCast(label_w)) + 2;
        const box_w: i32 = @max(4, r.w - @as(i32, @intCast(label_w)) - 2);
        for (fields, 0..) |fd, i| {
            const here = i == cur;
            _ = ui.screen.text(r.x, y, fd.label, if (here) bold else normal, label_w);
            if (fd.check) {
                _ = ui.screen.text(box_x, y, if (fd.checked) "[x]" else "[ ]", if (here) selected else normal, 3);
            } else {
                ui.screen.fill(box_x, y, box_w, 1, if (here) selected else dim);
                const shown = if (fd.secret) blk: {
                    const stars = try ui.arena.alloc(u8, bufs[i].items.len);
                    @memset(stars, '*');
                    break :blk stars;
                } else bufs[i].items;
                const view_w: usize = @intCast(box_w - 2);
                const col = term.columns(shown[0..pos[i]]);
                const off = if (col >= view_w) col - view_w + 1 else 0;
                _ = ui.screen.text(box_x + 1, y, shown[term.byteAtColumn(shown, off)..], if (here) selected else dim, view_w);
                if (here) ui.screen.cursor = .{ .x = @intCast(box_x + 1 + @as(i32, @intCast(col - off))), .y = @intCast(y) };
            }
            y += 2;
        }
        if (err_msg) |m| _ = ui.screen.text(r.x, y, m, danger, @intCast(r.w));
        if (f.check) ui.screen.cursor = null;

        const b = &bufs[cur];
        switch (try ui.key()) {
            .char => |c| {
                if (f.check) {
                    if (c == ' ') f.checked = !f.checked;
                    continue;
                }
                if (c < 0x20 or c > 0x10ffff) continue;
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &tmp) catch continue;
                try b.insertSlice(ui.arena, pos[cur], tmp[0..n]);
                pos[cur] += n;
                err_msg = null;
            },
            .backspace => if (!f.check and pos[cur] > 0) {
                var q = pos[cur] - 1;
                while (q > 0 and (b.items[q] & 0xC0) == 0x80) q -= 1;
                b.replaceRange(ui.arena, q, pos[cur] - q, &.{}) catch {};
                pos[cur] = q;
                err_msg = null;
            },
            .delete => if (!f.check and pos[cur] < b.items.len) {
                var e = pos[cur] + 1;
                while (e < b.items.len and (b.items[e] & 0xC0) == 0x80) e += 1;
                b.replaceRange(ui.arena, pos[cur], e - pos[cur], &.{}) catch {};
            },
            .left => if (!f.check and pos[cur] > 0) {
                pos[cur] -= 1;
                while (pos[cur] > 0 and (b.items[pos[cur]] & 0xC0) == 0x80) pos[cur] -= 1;
            },
            .right => if (!f.check and pos[cur] < b.items.len) {
                pos[cur] += 1;
                while (pos[cur] < b.items.len and (b.items[pos[cur]] & 0xC0) == 0x80) pos[cur] += 1;
            },
            .home => if (!f.check) {
                pos[cur] = 0;
            },
            .end => if (!f.check) {
                pos[cur] = b.items.len;
            },
            .up, .backtab => if (cur > 0) {
                cur -= 1;
            },
            .down, .tab => if (cur + 1 < fields.len) {
                cur += 1;
            },
            .enter => {
                var more_text = false;
                for (fields[cur + 1 ..]) |o| if (!o.check) {
                    more_text = true;
                };
                if (more_text) {
                    cur += 1;
                    continue;
                }
                // Accept: everything is checked, the first wrong field is shown.
                for (fields, bufs) |*fd, bf| fd.text = bf.items;
                var bad: ?usize = null;
                for (fields, 0..) |fd, i| {
                    if (fd.check) continue;
                    if (fd.validate) |v| if (v(fd.text)) |m| {
                        err_msg = m;
                        bad = i;
                        break;
                    };
                    if (fd.same_as) |o| if (!std.mem.eql(u8, fd.text, fields[o].text)) {
                        err_msg = fd.mismatch;
                        bad = i;
                        break;
                    };
                }
                if (bad) |i| {
                    cur = i;
                    continue;
                }
                return true;
            },
            .esc => {
                for (fields, bufs) |*fd, bf| fd.text = bf.items;
                return false;
            },
            else => {},
        }
    }
}

const Scr = enum {
    checks,
    firmware,
    disk,
    partitioning,
    bootloader,
    root_fs,
    cfdisk,
    root,
    root_format,
    esp,
    esp_type,
    esp_format,
    bios_boot,
    mounts,
    hostname,
    root_pw,
    user,
    timezone,
    keymap,
    encrypt,
    network,
    services,
    ssh,
    other,
    boot_entry,
    snapshots,
    repo_pick,
    packages,
    summary,
};

const Draft = struct {
    disk: ?Disk = null,
    /// Install for BIOS although the live system booted with UEFI.
    force_bios: bool = false,
    partitioning: answers_mod.Partitioning = .auto,
    /// Partition by hand with cfdisk first, then continue as with existing partitions.
    manual: bool = false,
    /// The root filesystem (SPEC.md 5.3.4).
    root_fs: fs_mod.Fs = .ext4,
    /// The boot loader (SPEC.md 5.6.8).
    bootloader: bl_mod.Bootloader = .dklilo,
    root: ?Partition = null,
    esp: ?Partition = null,
    bios_boot: ?Partition = null,
    format_root: bool = true,
    format_esp: bool = false,
    set_esp_type: bool = false,
    set_bios_boot_type: bool = false,
    /// Free space only: the NTFS partition to shrink first, and by how much.
    shrink: ?[]const u8 = null,
    shrink_gib: u64 = 0,
    /// Manual partitioning only: further mount points, and the root's fstab options.
    mounts: []const answers_mod.Mount = &.{},
    system_snapshots: bool = true,
    root_options: ?[]const u8 = null,
    hostname: []const u8 = "dkrescue",
    root_pw: []const u8 = "",
    user: []const u8 = "",
    user_pw: []const u8 = "",
    /// The first user can use sudo (is in the wheel group) unless unticked.
    user_admin: bool = true,
    extra_users: []const answers_mod.ExtraUser = &.{},
    timezone: []const u8 = "UTC",
    keymap: []const u8 = "us",
    /// Encrypt the root with this (null: don't).
    passphrase: ?[]const u8 = null,
    text_login_entry: bool = false,
    packages: []const []const u8 = &.{},
    keep_repo: bool = false,
    trust_medium_key: bool = false,
    /// Packages and the upgrade come from the live system's repositories, over the network.
    online: bool = false,
    /// Upgrade what the image installed before adding packages.
    upgrade: bool = false,
    /// Per probe service: switched on at boot (starts as the image has it).
    svc_on: []bool = &.{},
    ssh: ?answers_mod.Ssh = null,
    /// The installer's default is enforcing, as AlmaLinux has it; null leaves the image's config alone.
    selinux: ?answers_mod.SelinuxMode = .enforcing,
    domain: ?[]const u8 = null,
    network: ?answers_mod.Network = null,

    /// Forgets everything chosen about partitions (another disk, a new table).
    fn resetPartitions(self: *Draft) void {
        self.root = null;
        self.esp = null;
        self.bios_boot = null;
        self.format_root = true;
        self.format_esp = false;
        self.set_esp_type = false;
        self.set_bios_boot_type = false;
        self.shrink = null;
        self.shrink_gib = 0;
        self.mounts = &.{};
        self.root_options = null;
    }
};

fn isEspType(t: ?[]const u8) bool {
    const s = t orelse return false;
    return std.ascii.eqlIgnoreCase(s, files.guid_esp) or std.ascii.eqlIgnoreCase(s, "0xef");
}

fn isBiosBootType(t: ?[]const u8) bool {
    const s = t orelse return false;
    return std.ascii.eqlIgnoreCase(s, files.guid_bios_boot);
}

fn hostnameError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validHostname(s)) null else "Not a valid hostname (letters, digits, hyphens and dots; no leading or trailing hyphen).";
}

fn domainError(s: []const u8) ?[]const u8 {
    if (s.len == 0) return null;
    return if (answers_mod.validHostname(s)) null else "Not a valid domain name.";
}

fn userError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validUsername(s)) null else "Not a valid user name (lowercase letters, digits, _ and -; starts with a letter or _).";
}

fn timezoneError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validTimezone(s)) null else "Not a valid zone name, for example Europe/Berlin.";
}

fn keymapError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validKeymap(s)) null else "Not a valid keymap name (letters, digits and . _ - +).";
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len > 0) null else "This can't be empty.";
}

/// Runs the screens. Returns null if the user backed out of the first
/// screen; error.Quit on Ctrl-C.
pub fn run(ui: *Ui, p_in: Probe, env: Env) !?Done {
    var p = p_in;
    var d: Draft = .{};
    var stack: std.ArrayList(Scr) = .empty;
    try stack.append(ui.arena, .checks);

    // How the live system booted; `p.firmware` is what the new system is installed for.
    const booted = p_in.firmware;
    while (stack.items.len > 0) {
        p.firmware = if (d.force_bios) .bios else booted;
        const cur = stack.items[stack.items.len - 1];
        var go: ?Scr = null; // next screen; null = Esc, go back
        switch (cur) {
            .checks => {
                // About the live system, not the new one: how it really booted.
                const ok = try screenChecks(ui, p_in, env);
                if (ok == .quit) return null;
                // A BIOS boot has no choice: UEFI boot entries can't be made from it.
                if (ok == .go) go = if (booted == .uefi) .firmware else .disk;
            },
            .firmware => {
                if (try screenFirmware(ui, &d)) go = .disk;
            },
            .disk => {
                if (try screenDisk(ui, p, &d)) go = .partitioning;
            },
            .partitioning => {
                if (try screenPartitioning(ui, p, env, &d)) go = .bootloader;
            },
            .bootloader => {
                // Existing partitions: the filesystem is only asked about once root is chosen.
                if (try screenBootloader(ui, p, &d)) go = if (d.manual) .cfdisk else if (d.partitioning == .existing) .root else .root_fs;
            },
            .root_fs => {
                if (try screenRootFs(ui, p, &d)) {
                    if (d.partitioning == .existing) {
                        go = .esp;
                    } else if (hasOtherDrives(p, &d)) {
                        go = .mounts;
                    } else {
                        d.mounts = &.{};
                        go = .hostname;
                    }
                }
            },
            .cfdisk => {
                if (try screenCfdisk(ui, &p, &d)) go = .root;
            },
            .root => {
                if (try screenRoot(ui, &d)) go = if (fs_mod.keptRoot(d.root.?.fstype) != null) .root_format else .root_fs;
            },
            .root_format => {
                if (try screenRootFormat(ui, p, &d)) go = if (d.format_root) .root_fs else .esp;
            },
            .esp => {
                if (try screenEsp(ui, p, &d)) go = afterEsp(p, &d, .esp);
            },
            .esp_type => {
                if (try screenEspType(ui, &d)) go = afterEsp(p, &d, .esp_type);
            },
            .esp_format => {
                if (try screenEspFormat(ui, &d)) go = afterEsp(p, &d, .esp_format);
            },
            .bios_boot => {
                if (try screenBiosBoot(ui, &d)) go = .mounts;
            },
            .mounts => {
                if (try screenMounts(ui, p, &d)) go = .hostname;
            },
            .hostname => {
                while (try input(ui, "Hostname", "Name for this computer.", d.hostname, .{ .validate = hostnameError })) |v| {
                    d.hostname = v;
                    // The domain is optional: empty means none. Esc comes back to the hostname.
                    if (try input(ui, "Domain", "Domain name of this network, for example example.org. Leave empty for none. /etc/hosts gets host.domain.", d.domain orelse "", .{ .validate = domainError })) |dom| {
                        d.domain = if (dom.len == 0) null else dom;
                        go = .root_pw;
                        break;
                    }
                }
            },
            .root_pw => {
                if (try screenRootPassword(ui, &d)) go = .user;
            },
            .user => {
                if (try screenUsers(ui, p, &d)) go = .timezone;
            },
            .timezone => {
                const zones = if (ui.io) |io| try probe_mod.zoneList(ui.arena, io, probe_mod.imageRoot(io)) else &[_][]const u8{};
                if (zones.len > 0) {
                    if (try zonePicker(ui, zones, d.timezone)) |v| {
                        d.timezone = v;
                        go = .keymap;
                    }
                } else while (try input(ui, "Timezone", "A zone name from /usr/share/zoneinfo, for example UTC or Europe/Berlin.", d.timezone, .{ .validate = timezoneError })) |v| {
                    if (zoneMissing(ui, v)) {
                        _ = try message(ui, "Timezone", &.{ui.fmt("There is no zone {s} in /usr/share/zoneinfo.", .{v})}, warn, "Enter: back");
                    } else {
                        d.timezone = v;
                        go = .keymap;
                        break;
                    }
                }
            },
            .keymap => {
                if (try input(ui, "Console keymap", "Keymap for the text console, for example us or de.", d.keymap, .{ .validate = keymapError })) |v| {
                    d.keymap = v;
                    go = next(ui, p, &d, .keymap);
                }
            },
            .encrypt => {
                if (try screenEncrypt(ui, &d)) go = next(ui, p, &d, .encrypt);
            },
            .boot_entry => {
                if (try yesNo(ui, "Text login boot entry", "Add a boot menu entry that stops at a text login instead of the desktop? The normal entry stays the default.", "add the entry", "no extra entry", d.text_login_entry)) |v| {
                    d.text_login_entry = v;
                    go = next(ui, p, &d, .boot_entry);
                }
            },
            .snapshots => {
                if (try yesNo(ui, "System snapshots", "The disk is laid out so that the system can be rolled back to an earlier state, leaving home folders and logs as they are. Take system snapshots?", "yes", "no (can be turned on later)", d.system_snapshots)) |v| {
                    d.system_snapshots = v;
                    go = next(ui, p, &d, .snapshots);
                }
            },
            .network => {
                if (try screenNetwork(ui, &p, &d)) go = next(ui, p, &d, .network);
            },
            .services => {
                if (try screenServices(ui, p, &d)) go = next(ui, p, &d, .services);
            },
            .ssh => {
                if (try screenSsh(ui, &p, &d)) go = next(ui, p, &d, .ssh);
            },
            .other => {
                if (try screenOther(ui, p, &d)) go = next(ui, p, &d, .other);
            },
            .repo_pick => {
                if (try screenRepoPick(ui, &p, env, &d)) go = if (p.repo != null or d.online) .packages else .summary;
            },
            .packages => {
                if (try screenPackages(ui, p.repo, &d)) go = .summary;
            },
            .summary => {
                if (try screenSummary(ui, p, env, &d)) |done| return done;
            },
        }
        if (go) |g| try stack.append(ui.arena, g) else _ = stack.pop();
    }
    return null;
}

/// The screen after `from`, skipping those that don't apply to this image:
/// services, ssh, the other options, the repository packages, the summary.
fn next(ui: *Ui, p: Probe, d: *Draft, from: Scr) Scr {
    var cur = from;
    while (true) {
        cur = switch (cur) {
            .keymap => .encrypt,
            .encrypt => .network,
            .network => .services,
            .services => .ssh,
            .ssh => .other,
            .other => .boot_entry,
            .boot_entry => .snapshots,
            .snapshots => .repo_pick,
            else => .summary,
        };
        switch (cur) {
            .encrypt => if (mayEncrypt(p, d)) return cur,
            .network => if (p.net_stack != .none) return cur,
            .services => if (p.services.len > 0) return cur,
            .ssh => if (sshdTicked(p, d)) return cur else {
                d.ssh = null; // sshd may have been unticked after the SSH screens
            },
            .other => if (p.selinux) return cur,
            .boot_entry => if (mayAddTextEntry(p, d)) return cur,
            .snapshots => if (plan_mod.snapshotLayout(p, d.partitioning, d.bootloader, d.root_fs)) return cur,
            .repo_pick => {
                const online = liveOnline(ui);
                if (p.repo != null and !online) return .packages;
                const cands = probe_mod.repoCandidates(ui.arena, p, if (d.disk) |dk| dk.name else "") catch return .summary;
                if (cands.len > 0 or online or p.repo != null) return cur;
            },
            else => return cur,
        }
    }
}

/// Encryption: the whole disk, dklilo, and an image that can unlock it.
fn mayEncrypt(p: Probe, d: *const Draft) bool {
    return p.luks and d.partitioning == .auto and d.bootloader == .dklilo and d.root_fs != .zfs;
}

/// The text login entry is worth asking about when there is a login screen to skip.
fn mayAddTextEntry(p: Probe, d: *const Draft) bool {
    return p.text_boot and d.bootloader == .dklilo and (probe_mod.findService(p.services, "greetd") != null or probe_mod.findService(p.services, "sddm") != null);
}

/// Asks whether to encrypt, loads the chosen keymap on this console (the passphrase has to be typed the way the
/// boot prompt will read it), then asks for the passphrase twice.
fn screenEncrypt(ui: *Ui, d: *Draft) !bool {
    while (true) {
        const want = try yesNo(ui, "Encryption", "Encrypt the root partition? A passphrase is then needed at every boot, and without it the data is gone. /boot (kernels) is not encrypted.", "encrypt the root", "no encryption", d.passphrase != null) orelse return false;
        if (!want) {
            d.passphrase = null;
            return true;
        }
        if (ui.io) |io| {
            const ok = if (std.process.run(ui.arena, io, .{ .argv = &.{ "loadkeys", "-q", d.keymap } })) |r| r.term.success() else |_| false;
            if (!ok) {
                const why = ui.fmt("The keymap {s} could not be loaded here, so the passphrase would be typed in another layout than the boot prompt may use. Go on anyway?", .{d.keymap});
                if (!(try yesNo(ui, "Keymap not loaded", why, "go on", "go back", false) orelse false)) continue;
            }
        }
        var f = [_]Field{
            .{ .label = "Passphrase", .secret = true, .text = d.passphrase orelse "", .validate = answers_mod.passphraseError },
            .{ .label = "Confirm", .secret = true, .text = d.passphrase orelse "", .same_as = 0, .mismatch = "The two passphrases don't match." },
        };
        if (!try form(ui, "Disk passphrase", ui.fmt("At least 8 characters. It is typed with the {s} keymap, now and at boot.", .{d.keymap}), &f, null)) continue;
        d.passphrase = f[0].text;
        return true;
    }
}

/// Whether sshd starts at boot as the services list now stands.
fn sshdTicked(p: Probe, d: *const Draft) bool {
    for (p.services, 0..) |sv, i| {
        if (std.mem.eql(u8, sv.name, "sshd")) return if (d.svc_on.len == p.services.len) d.svc_on[i] else sv.wanted();
    }
    return false;
}

/// The screen after the ESP choices, skipping those that don't apply.
fn afterEsp(p: Probe, d: *Draft, from: Scr) Scr {
    if (from == .esp) {
        if (d.esp) |e| {
            if (!isEspType(e.parttype)) return .esp_type;
            return .esp_format;
        }
    }
    if (from == .esp_type) {
        if (d.esp != null) return .esp_format;
    }
    // BIOS on GPT needs a BIOS boot partition.
    if (p.firmware == .bios) if (d.disk) |disk| if (disk.table) |t| if (std.mem.eql(u8, t, "gpt")) {
        for (disk.partitions) |q| if (isBiosBootType(q.parttype)) return .mounts;
        return .bios_boot;
    };
    return .mounts;
}

const CheckResult = enum { go, back, quit };

fn screenChecks(ui: *Ui, p: Probe, env: Env) !CheckResult {
    var lines: std.ArrayList(Line) = .empty;
    var fatal = false;
    const L = struct {
        fn add(l: *std.ArrayList(Line), u: *Ui, ok: bool, comptime f: []const u8, args: anytype) !void {
            const t = u.fmt(f, args);
            try l.append(u.arena, .{ .text = u.fmt("[{s}] {s}", .{ if (ok) "ok" else "!!", t }), .attr = if (ok) good else danger });
        }
    };
    try L.add(&lines, ui, env.is_root, "Running as root", .{});
    if (!env.is_root) fatal = true;
    try L.add(&lines, ui, p.is_live, "Running from the live disc", .{});
    if (!p.is_live) fatal = true;
    try lines.append(ui.arena, .{
        .text = ui.fmt("[ok] Firmware: {s}", .{if (p.firmware == .uefi) "UEFI" else "BIOS"}),
        .attr = good,
    });
    if (p.firmware == .uefi and !p.efivars_rw) {
        try lines.append(ui.arena, .{ .text = "[!!] EFI variables are not writable: only a removable-media install is possible", .attr = warn });
    }
    if (p.secure_boot orelse false) {
        try lines.append(ui.arena, .{ .text = "[!!] Secure Boot is on. The installed system is not signed:", .attr = warn });
        try lines.append(ui.arena, .{ .text = "     it will not start until Secure Boot is turned off.", .attr = warn });
    }
    for (p.disks) |disk| {
        if (p.holdsLiveMedium(disk)) continue;
        const found = try windows.onDisk(ui.arena, disk);
        if (found.len > 0) try lines.append(ui.arena, .{ .text = ui.fmt("[!!] {s}: Windows or NTFS data found", .{disk.path}), .attr = warn });
        for (disk.partitions) |q| {
            if (q.ntfsCutShort()) try lines.append(ui.arena, .{ .text = ui.fmt("[!!] {s}: NTFS is larger than the partition", .{q.path}), .attr = danger });
            if (q.ntfs_problem) |problem| try lines.append(ui.arena, .{ .text = ui.fmt("[!!] {s}: {s}.", .{ q.path, problem.text() }), .attr = warn });
        }
    }
    if (env.missing.len == 0) {
        try L.add(&lines, ui, true, "All required programs are present", .{});
    } else {
        for (env.missing) |m| {
            try lines.append(ui.arena, .{ .text = ui.fmt("[!!] Missing program: {s}", .{m}), .attr = if (env.dry_run) warn else danger });
        }
        if (!env.dry_run) fatal = true;
    }
    try lines.append(ui.arena, .{ .text = "" });
    if (fatal) {
        try lines.append(ui.arena, .{ .text = "The installer can't continue. Press Enter to quit.", .attr = danger });
        _ = try viewer(ui, "Checks", lines.items, "Enter: quit");
        return .quit;
    }
    try lines.append(ui.arena, .{ .text = "Nothing is written to any disk until you confirm the summary.", .attr = bold });
    const ok = try viewer(ui, "Checks", lines.items, "Enter: continue   Esc: quit");
    return if (ok) .go else .quit;
}

fn screenFirmware(ui: *Ui, d: *Draft) !bool {
    const items = [_]Item{
        .{ .label = "UEFI (detected)", .sub = "The live system booted with UEFI." },
        .{ .label = "BIOS (legacy)", .sub = "For a computer that will boot the new system in BIOS/legacy mode." },
    };
    const pick = try menu(ui, "Boot mode", "How will this computer boot the new system?", &items, if (d.force_bios) 1 else 0) orelse return false;
    const bios = pick == 1;
    if (bios != d.force_bios) {
        // Which partitions are needed, and which boot loaders work, depend on it.
        d.force_bios = bios;
        d.resetPartitions();
        if (!bl_mod.info(d.bootloader).bios) d.bootloader = .dklilo;
    }
    return true;
}

fn screenDisk(ui: *Ui, p: Probe, d: *Draft) !bool {
    var items: std.ArrayList(Item) = .empty;
    var disks: std.ArrayList(Disk) = .empty;
    // Eligible disks first, then the ones that aren't, with the reason.
    for ([_]bool{ true, false }) |want_ok| {
        for (p.disks) |disk| {
            const why = probe_mod.ineligible(p, disk, false);
            if ((why == null) != want_ok) continue;
            const head = ui.fmt("/dev/{s}  {s}  {s}  {s}", .{
                disk.name,            fmtSize(ui.arena, disk.size),
                disk.model orelse "", transportName(disk.transport),
            });
            if (why) |w| {
                try items.append(ui.arena, .{ .label = head, .sub = ui.fmt("not available: {s}", .{w.text()}), .enabled = false });
            } else if (probe_mod.ineligible(p, disk, true)) |w| {
                try items.append(ui.arena, .{ .label = head, .sub = ui.fmt("not available: {s}", .{w.text()}), .enabled = false });
            } else if ((try windows.onDisk(ui.arena, disk)).len > 0) {
                try items.append(ui.arena, .{ .label = head, .sub = ui.fmt("WINDOWS or NTFS data: {s}", .{describeContents(ui.arena, disk) orelse ""}), .sub_attr = danger });
            } else if (describeContents(ui.arena, disk)) |c| {
                try items.append(ui.arena, .{ .label = head, .sub = ui.fmt("contains data: {s}", .{c}), .sub_attr = warn });
            } else {
                try items.append(ui.arena, .{ .label = head, .sub = "empty" });
            }
            try disks.append(ui.arena, disk);
        }
    }
    if (items.items.len == 0) {
        _ = try message(ui, "Disk", &.{"No disks were found."}, danger, "Esc: back");
        return false;
    }
    const pick = try menu(ui, "Choose the disk to install to", "Disks that can't be used are listed with the reason.", items.items, 0) orelse return false;
    d.disk = disks.items[pick];
    d.resetPartitions();
    return true;
}

const ShrinkChoices = union(enum) { ok: []const Partition, refused: []const u8 };

/// The NTFS partitions of `disk` that can give up room for a system, or why none can.
fn shrinkable(ui: *Ui, p: Probe, disk: Disk) !ShrinkChoices {
    var list: std.ArrayList(Partition) = .empty;
    var reason: []const u8 = "There is no Windows partition on this disk.";
    for (disk.partitions) |q| {
        // The recovery partition and other small NTFS volumes are left alone.
        if (q.ntfs_bytes == null or q.size < 16 * shrink_mod.GiB) continue;
        if (try shrink_mod.why(ui.arena, p, q)) |text| {
            reason = text;
            continue;
        }
        const max = shrink_mod.maxGiB(q);
        if (max == 0) {
            reason = ui.fmt("{s} is too full to be shrunk.", .{q.path});
            continue;
        }
        // The same conditions as for unused space, on the disk as it would be.
        switch (try shrink_mod.shrink(ui.arena, p, disk, q.name, max)) {
            .refused => |why| reason = why,
            .ok => |s| switch (try plan_mod.freeSpace(ui.arena, p, s.disk, null)) {
                .ok => try list.append(ui.arena, q),
                .refused => |why| reason = why,
            },
        }
    }
    return if (list.items.len > 0) .{ .ok = list.items } else .{ .refused = reason };
}

/// Which Windows partition, and how many GiB it gives up. Null for Esc.
fn screenShrink(ui: *Ui, choices: []const Partition) !?struct { part: []const u8, gib: u64 } {
    var part = choices[0];
    if (choices.len > 1) {
        const list = try partitionItems(ui, choices, null);
        const pick = try menu(ui, "Shrink Windows", "Which partition gives up the room?", list.items, 0) orelse return null;
        part = choices[list.idx[pick]];
    }
    const max = shrink_mod.maxGiB(part);
    const intro = ui.fmt("{s} is {s}. How many GiB should the new system get? At most {d}. Windows keeps the rest. BACK UP your files first: nothing is changed until you confirm the summary.", .{ part.path, fmtSize(ui.arena, part.size), max });
    var text: []const u8 = ui.fmt("{d}", .{max / 2});
    while (true) {
        text = try input(ui, "Shrink Windows", intro, text, .{ .validate = nonEmpty }) orelse return null;
        const gib = std.fmt.parseInt(u64, text, 10) catch 0;
        if (gib >= 1 and gib <= max) return .{ .part = part.name, .gib = gib };
        _ = try message(ui, "Shrink Windows", &.{ui.fmt("Give a whole number from 1 to {d}.", .{max})}, warn, "Enter or Esc: back");
    }
}

fn screenPartitioning(ui: *Ui, p: Probe, env: Env, d: *Draft) !bool {
    const disk = d.disk.?;
    const has_table = disk.table != null;
    var target = p;
    if (d.force_bios) target.firmware = .bios;
    const room = try plan_mod.freeSpace(ui.arena, target, disk, null);
    const windows_room = try shrinkable(ui, target, disk);
    const items = [_]Item{
        .{ .label = "Erase the disk and partition it automatically", .sub = ui.fmt("GPT: BIOS boot 1 MiB, ESP {s}, root (the rest; ext4 unless you choose another next). Everything on the disk is lost.", .{espSize(probe_mod.autoEspMiB(disk.size, p.rootfs_size, false))}) },
        .{
            .label = "Partition by hand with cfdisk",
            .sub = if (env.cfdisk) "Runs cfdisk on the disk. This writes to the disk before the summary." else "cfdisk was not found.",
            .sub_attr = if (env.cfdisk) warn else dim,
            .enabled = env.cfdisk,
        },
        .{
            .label = "Use the existing partitions",
            .sub = if (has_table) "For a disk partitioned with fdisk, gdisk, parted or similar. Nothing is created or resized." else "The disk has no partition table.",
            .enabled = has_table,
        },
        switch (room) {
            .ok => |s| .{
                .label = "Install into the unused space (beside Windows)",
                .sub = ui.fmt("Makes one new partition in {s} of unused space and shares {s}. No other partition is formatted, resized or deleted.", .{ fmtSize(ui.arena, s.free.bytes()), s.esp.path }),
            },
            .refused => |why| .{
                .label = "Install into the unused space (beside Windows)",
                .sub = why,
                .sub_attr = warn,
                .enabled = false,
            },
        },
        .{
            .label = "Shrink Windows to make room",
            .sub = switch (windows_room) {
                .ok => "Makes the Windows partition smaller, keeping its files, and installs into the space that frees.",
                .refused => |why| why,
            },
            .sub_attr = if (windows_room == .ok) dim else warn,
            .enabled = windows_room == .ok,
        },
    };
    const start: usize = if (d.manual) 1 else switch (d.partitioning) {
        .auto => 0,
        .existing => if (has_table) 2 else 0,
        .@"free-space" => if (d.shrink != null) 4 else 3,
    };
    const pick = try menu(ui, ui.fmt("Partitioning /dev/{s}", .{disk.name}), "", &items, start) orelse return false;
    const chosen: answers_mod.Partitioning = switch (pick) {
        0 => .auto,
        3, 4 => .@"free-space",
        else => .existing,
    };
    if (pick == 4) {
        const wanted = try screenShrink(ui, windows_room.ok) orelse return false;
        d.resetPartitions();
        d.shrink = wanted.part;
        d.shrink_gib = wanted.gib;
    } else if (chosen != d.partitioning or d.shrink != null) d.resetPartitions();
    d.manual = pick == 1;
    d.partitioning = chosen;
    return true;
}

/// 5.3.2: says that cfdisk writes right away, asks for the disk's name, runs
/// cfdisk on the real terminal, then probes again so the choices that follow
/// (5.3.3) see the new partitions.
fn screenCfdisk(ui: *Ui, p: *Probe, d: *Draft) !bool {
    const disk = d.disk.?;
    const found = try windows.onDisk(ui.arena, disk);
    if (found.len > 0) {
        var warning: std.ArrayList(u8) = .empty;
        try warning.print(ui.arena, "Found: {s}. cfdisk is not protected: deleting or resizing these destroys them, without the question asked before formatting. Its Resize does NOT shrink Windows: it cuts the end off, files and all. To make room, use Windows Disk Management (Shrink Volume), then install into the unused space. Back up first. In Windows, turn off Fast Startup and use Shut down (not Sleep or Hibernate) before changing this disk.", .{try std.mem.join(ui.arena, ", ", found)});
        if (!try viewer(ui, "Windows is on this disk", &.{.{ .text = warning.items, .attr = danger }}, "Enter: continue   Esc: back")) return false;
    }
    const prompt = ui.fmt("cfdisk changes /dev/{s} as soon as you choose Write in it; nothing asks again after that. Anything on the disk that you delete or resize is lost. To start cfdisk, type the disk's name ({s}) and press Enter.", .{ disk.name, disk.name });
    if (try input(ui, "Partition by hand", prompt, "", .{ .expect = disk.name, .mismatch = "That is not the disk's name." }) == null) return false;
    const t = ui.terminal orelse return error.NeedsTerminal;
    t.pause();
    var failed = false;
    if (std.process.spawn(t.io, .{ .argv = &.{ "cfdisk", disk.path } })) |child| {
        var c = child;
        const term_status = c.wait(t.io) catch null;
        failed = term_status == null or !term_status.?.success();
    } else |_| failed = true;
    t.unpause();
    ui.screen.invalidate();

    const fresh = probe_mod.live(ui.arena, t.io) catch {
        _ = try message(ui, "Partition by hand", &.{"The disk could not be read again after cfdisk. Quit and start the installer again."}, danger, "Enter or Esc: back");
        return false;
    };
    const repo = p.repo;
    p.* = fresh;
    p.repo = repo;
    const nd = fresh.findDisk(disk.name) orelse return false;
    d.disk = nd;
    d.resetPartitions();
    if (failed) {
        _ = try message(ui, "Partition by hand", &.{"cfdisk did not exit cleanly. The disk was read again; check the partitions on the next screens."}, warn, "Enter: continue");
    }
    for (nd.partitions) |q| if (q.ntfsCutShort()) {
        _ = try message(ui, "Windows was cut short", &.{try plan_mod.ntfsCutShortText(ui.arena, q)}, danger, "Enter or Esc: back, then run cfdisk again");
        return false;
    };
    if (nd.table == null or nd.partitions.len == 0) {
        _ = try message(ui, "Partition by hand", &.{"The disk has no partitions. Go back and run cfdisk again, or choose automatic partitioning."}, danger, "Enter or Esc: back");
        return false;
    }
    return true;
}

fn partitionItems(ui: *Ui, parts: []const Partition, skip: ?[]const u8) !struct { items: []const Item, idx: []const usize } {
    var items: std.ArrayList(Item) = .empty;
    var idx: std.ArrayList(usize) = .empty;
    for (parts, 0..) |q, i| {
        if (skip) |s| if (std.mem.eql(u8, s, q.path)) continue;
        try items.append(ui.arena, .{
            .label = ui.fmt("{s}  {s}", .{ q.path, fmtSize(ui.arena, q.size) }),
            .detail = ui.fmt("{s}{s}{s}{s}", .{
                q.fstype orelse "no filesystem",
                if (q.label != null) " \"" else "",
                q.label orelse "",
                if (q.label != null) "\"" else "",
            }),
            .sub = if (q.parttype) |t| ui.fmt("type {s}", .{t}) else null,
        });
        try idx.append(ui.arena, i);
    }
    return .{ .items = items.items, .idx = idx.items };
}

/// The root filesystem (SPEC.md 5.3.4). Every filesystem is listed; one that cannot be
/// used is greyed with the reason (a missing tool, or what the installed system lacks).
fn screenBootloader(ui: *Ui, p: Probe, d: *Draft) !bool {
    var items: std.ArrayList(Item) = .empty;
    const fw: bl_mod.Firmware = if (p.firmware == .uefi) .uefi else .bios;
    for (bl_mod.all) |b| {
        const i = bl_mod.info(b);
        switch (try bl_mod.availability(ui.arena, b, fw, p.tools, p.paths)) {
            .ok => try items.append(ui.arena, .{
                .label = i.title,
                .sub = switch (b) {
                    .dklilo => "Reads ext2/3/4, btrfs and FAT (XFS and ZFS get a separate /boot). BIOS and UEFI.",
                    .grub => "Reads ext2/3/4, btrfs and XFS. BIOS and UEFI.",
                    .@"systemd-boot" => "Boots kernels from the EFI System Partition, so any root the kernel can mount works.",
                },
            }),
            .unusable => |why| try items.append(ui.arena, .{
                .label = i.title,
                .sub = why,
                .sub_attr = warn,
                .enabled = false,
            }),
        }
    }
    const pick = try menu(ui, "Boot loader", "Which boot loader should start the new system? Greyed ones say what is missing.", items.items, @backingInt(d.bootloader)) orelse return false;
    d.bootloader = bl_mod.all[pick];
    // Only dklilo boots a ZFS root: back to ext4, which every loader reads.
    if (d.root_fs == .zfs and d.bootloader != .dklilo) setRootFs(d, .ext4);
    return true;
}

fn setRootFs(d: *Draft, root_fs: fs_mod.Fs) void {
    // Options are particular to a filesystem, and are only tried once the root has been formatted.
    if (root_fs != d.root_fs) d.root_options = null;
    d.root_fs = root_fs;
}

/// Whether dklilo can't read this root, so /boot has to be its own partition.
fn needsBoot(d: *const Draft, root_fs: fs_mod.Fs) bool {
    return d.bootloader == .dklilo and !bl_mod.canReadRoot(d.bootloader, root_fs);
}

/// What `fs.availability` is told for `/`. A separate /boot is made by the installer, or (existing partitions)
/// chosen on the Mount points screen, which does not go on without it.
fn rootCheck(p: Probe, d: *const Draft, root_fs: fs_mod.Fs) fs_mod.BootCheck {
    return .{
        .readable = bl_mod.canReadRoot(d.bootloader, root_fs) or needsBoot(d, root_fs),
        .loader = bl_mod.info(d.bootloader).name,
        .zfs = p.zfs and d.bootloader == .dklilo,
        .initramfs = p.initramfs,
    };
}

fn screenRootFs(ui: *Ui, p: Probe, d: *Draft) !bool {
    var items: std.ArrayList(Item) = .empty;
    for (fs_mod.all) |f| {
        const i = fs_mod.info(f);
        const av = try fs_mod.availability(ui.arena, f, p.tools, p.kernel_builtin, rootCheck(p, d, f));
        switch (av) {
            .ok => try items.append(ui.arena, .{
                .label = i.title,
                .sub = if (!needsBoot(d, f))
                    ui.fmt("Needs {s} (package {s}), found.", .{ i.tools[0], i.package })
                else if (d.partitioning == .existing)
                    "Needs a separate /boot partition: add it on the Mount points screen."
                else
                    "Gets a separate 2 GiB /boot partition.",
            }),
            .unusable => |why| try items.append(ui.arena, .{
                .label = i.title,
                .sub = why,
                .sub_attr = warn,
                .enabled = false,
            }),
        }
    }
    const intro = if (d.partitioning == .existing)
        ui.fmt("{s} will be FORMATTED and everything on it is lost. As what? Greyed ones say what is missing.", .{d.root.?.path})
    else
        "What should / be formatted as? Greyed ones say what is missing.";
    const pick = try menu(ui, "Root filesystem", intro, items.items, @backingInt(d.root_fs)) orelse return false;
    setRootFs(d, fs_mod.all[pick]);
    d.format_root = true;
    return true;
}

fn screenRoot(ui: *Ui, d: *Draft) !bool {
    const disk = d.disk.?;
    const list = try partitionItems(ui, disk.partitions, null);
    if (list.items.len == 0) {
        _ = try message(ui, "Root partition", &.{"The disk has no partitions."}, danger, "Esc: back");
        return false;
    }
    const pick = try menu(ui, "Root partition", "Which partition becomes /? Next you choose to keep or format it.", list.items, 0) orelse return false;
    d.root = disk.partitions[list.idx[pick]];
    d.format_root = true;
    return true;
}

/// For a root that already holds a filesystem: keeping it comes first, when it can be used.
fn screenRootFormat(ui: *Ui, p: Probe, d: *Draft) !bool {
    const root = d.root.?;
    const found = fs_mod.keptRoot(root.fstype).?;
    const why: ?[]const u8 = if (d.bootloader == .@"systemd-boot")
        "Not with systemd-boot: it moves everything in /boot away. Go back to change the boot loader."
    else switch (try fs_mod.availability(ui.arena, found, fs_mod.info(found).tools, p.kernel_builtin, rootCheck(p, d, found))) {
        .ok => null,
        .unusable => |w| w,
    };
    const items = [_]Item{
        .{
            .label = "Keep it as it is (not formatted)",
            .sub = why orelse if (needsBoot(d, found))
                "The system is copied over what is there. Needs a separate /boot partition (Mount points screen)."
            else
                "The system is copied over what is there: files with the same names are replaced.",
            .sub_attr = warn,
            .enabled = why == null,
        },
        .{ .label = "Format it", .sub = "Everything on it is lost. You choose the filesystem next.", .sub_attr = warn },
    };
    const start: usize = if (why == null) 0 else 1;
    const pick = try menu(ui, "Keep or format the root?", ui.fmt("{s}: {s}", .{ root.path, fs_mod.info(found).name }), &items, start) orelse return false;
    d.format_root = pick == 1;
    if (!d.format_root) setRootFs(d, found);
    return true;
}

fn screenEsp(ui: *Ui, p: Probe, d: *Draft) !bool {
    const disk = d.disk.?;
    const root = d.root.?;
    const list = try partitionItems(ui, disk.partitions, root.path);
    var items: std.ArrayList(Item) = .empty;
    var idx: std.ArrayList(?usize) = .empty;
    var start: usize = 0;
    var esp_count: usize = 0;
    for (list.items, list.idx) |it, i| {
        if (isEspType(disk.partitions[i].parttype)) {
            esp_count += 1;
            start = items.items.len;
        }
        try items.append(ui.arena, it);
        try idx.append(ui.arena, i);
    }
    if (esp_count != 1) start = 0;
    if (p.firmware == .bios) {
        try items.append(ui.arena, .{ .label = "No EFI System Partition", .sub = "The disk will boot on BIOS machines only." });
        try idx.append(ui.arena, null);
    }
    if (items.items.len == 0) {
        _ = try message(ui, "EFI System Partition", &.{"A UEFI install needs an EFI System Partition besides the root, and the disk has no other partition. Go back to cfdisk or to automatic partitioning."}, danger, "Enter or Esc: back");
        return false;
    }
    const intro = if (p.firmware == .uefi) "Which partition is the EFI System Partition? It must be FAT." else "Which partition is the EFI System Partition? (Optional on BIOS machines.)";
    const pick = try menu(ui, "EFI System Partition", intro, items.items, start) orelse return false;
    d.esp = if (idx.items[pick]) |i| disk.partitions[i] else null;
    d.format_esp = false;
    d.set_esp_type = false;
    d.bios_boot = null;
    d.set_bios_boot_type = false;
    return true;
}

fn screenEspType(ui: *Ui, d: *Draft) !bool {
    const e = d.esp.?;
    const items = [_]Item{
        .{ .label = "Set its type to EFI System", .sub = "One sfdisk --part-type step, shown in the summary." },
        .{ .label = "Leave its type alone", .sub = "The install will be refused: firmware can't find an ESP with the wrong type." },
    };
    const pick = try menu(ui, "Wrong partition type", ui.fmt("{s} is not typed as an EFI System Partition (type {s}).", .{ e.path, e.parttype orelse "none" }), &items, 0) orelse return false;
    d.set_esp_type = pick == 0;
    return true;
}

fn screenEspFormat(ui: *Ui, d: *Draft) !bool {
    const e = d.esp.?;
    const items = [_]Item{
        .{ .label = "Keep it as it is", .sub = "Other systems' bootloaders on it are kept. It must already be FAT." },
        .{ .label = "Format it as FAT32", .sub = "Everything on it is lost.", .sub_attr = warn },
    };
    const pick = try menu(ui, "Format the ESP?", ui.fmt("{s}: {s}", .{ e.path, e.fstype orelse "no filesystem" }), &items, if (d.format_esp) 1 else 0) orelse return false;
    d.format_esp = pick == 1;
    return true;
}

fn screenBiosBoot(ui: *Ui, d: *Draft) !bool {
    const disk = d.disk.?;
    var items: std.ArrayList(Item) = .empty;
    var idx: std.ArrayList(usize) = .empty;
    for (disk.partitions, 0..) |q, i| {
        if (!plan_mod.biosBootCandidate(q)) continue;
        if (std.mem.eql(u8, q.path, d.root.?.path)) continue;
        if (d.esp) |e| if (std.mem.eql(u8, q.path, e.path)) continue;
        try items.append(ui.arena, .{
            .label = ui.fmt("{s}  {s}", .{ q.path, fmtSize(ui.arena, q.size) }),
            .detail = "no filesystem",
            .sub = "Its type will be set to BIOS boot and its contents overwritten.",
            .sub_attr = warn,
        });
        try idx.append(ui.arena, i);
    }
    if (items.items.len == 0) {
        _ = try message(ui, "BIOS boot partition", &.{"Booting a GPT disk on a BIOS machine needs a BIOS boot partition. Only a partition of 1 to 16 MiB with no filesystem can be used, and there is none. Make one with fdisk or gdisk, then run the installer again."}, danger, "Esc: back");
        return false;
    }
    const pick = try menu(ui, "BIOS boot partition", "A GPT disk on a BIOS machine needs a BIOS boot partition (1 MiB or more) for dklilo's stage 2.", items.items, 0) orelse return false;
    d.bios_boot = disk.partitions[idx.items[pick]];
    d.set_bios_boot_type = true;
    return true;
}

/// A partition that could be given a mount point, and the disk it is on.
const Candidate = struct { disk: Disk, part: Partition };

/// Whether the partition can be given a mount point in this layout (not counting those that have one).
fn mountable(p: Probe, d: *const Draft, disk: Disk, q: Partition) bool {
    if (!std.mem.eql(u8, disk.kind, "disk") or p.holdsLiveMedium(disk) or disk.read_only) return false;
    if (q.mounted or isBiosBootType(q.parttype) or inUse(d, q)) return false;
    if (d.partitioning != .existing) {
        const target_disk = if (d.disk) |t| std.mem.eql(u8, t.path, disk.path) else false;
        // The whole disk is erased; with free space, its EFI System Partition is the one being shared.
        if (target_disk and (d.partitioning == .auto or isEspType(q.parttype))) return false;
    }
    return true;
}

fn hasOtherDrives(p: Probe, d: *const Draft) bool {
    for (p.disks) |disk| {
        if (disk.whole()) |q| if (mountable(p, d, disk, q)) return true;
        for (disk.partitions) |q| if (mountable(p, d, disk, q)) return true;
    }
    return false;
}

/// The filesystem now on a partition or bare drive ("" for none).
fn fstypeOf(p: Probe, device: []const u8) []const u8 {
    for (p.disks) |disk| if (disk.findVolume(device)) |q| return q.fstype orelse "";
    return "";
}

/// Whether the partition is already the root, the ESP or the BIOS boot partition.
fn inUse(d: *const Draft, q: Partition) bool {
    // Only chosen with existing partitions; anything left from going back does not count.
    if (d.partitioning != .existing) return false;
    for ([_]?Partition{ d.root, d.esp, d.bios_boot }) |o| if (o) |used| if (std.mem.eql(u8, used.path, q.path)) return true;
    return false;
}

fn findMount(d: *const Draft, q: Partition) ?usize {
    for (d.mounts, 0..) |m, i| if (std.mem.eql(u8, m.device, q.path)) return i;
    return null;
}

/// 5.3.5: the mount points besides /, the ESP and the BIOS boot partition, and fstab options.
/// Nothing is written: the choices only go into the answers.
fn screenMounts(ui: *Ui, p: Probe, d: *Draft) !bool {
    // Going back and choosing another root or ESP can take a partition that had a mount point.
    var kept: std.ArrayList(answers_mod.Mount) = .empty;
    for (d.mounts) |m| {
        var usable = false;
        for (p.disks) |disk| if (disk.findVolume(m.device)) |q| if (mountable(p, d, disk, q)) {
            usable = true;
        };
        if (usable) try kept.append(ui.arena, m);
    }
    d.mounts = kept.items;
    const existing = d.partitioning == .existing;
    // The rows before the mount points themselves.
    const fixed: usize = if (existing) 3 else 2;

    var cur: usize = 0;
    while (true) {
        var items: std.ArrayList(Item) = .empty;
        try items.append(ui.arena, .{ .label = "Continue", .sub = if (d.mounts.len == 0) "No other mount points." else "Done with mount points." });
        try items.append(ui.arena, .{ .label = "Add a mount point", .sub = if (existing) "For example /home, /var, /boot or swap, on any disk." else "Use a partition on another drive, for example at /home or /data." });
        if (existing and d.root_fs != .zfs) try items.append(ui.arena, .{ .label = "Mount options for /", .detail = d.root_options orelse fs_mod.info(d.root_fs).fstab_options });
        for (d.mounts) |m| try items.append(ui.arena, if (mounts_mod.isSwap(m.at)) .{
            .label = ui.fmt("swap  on {s}", .{m.device}),
            .sub = if (m.format) "FORMAT as swap (mkswap)" else "keep the swap space on it",
            .sub_attr = if (m.format) warn else dim,
        } else .{
            .label = ui.fmt("{s}  on {s}", .{ m.at, m.device }),
            .sub = ui.fmt("{s}; options: {s}", .{
                if (m.format) ui.fmt("FORMAT as {s}", .{fs_mod.info(m.fs).name}) else "keep what is on it",
                m.options orelse mounts_mod.defaultOptions(m.at, if (m.format) "" else fstypeOf(p, m.device)),
            }),
            .sub_attr = if (m.format) warn else dim,
        });
        const pick = try menu(ui, if (existing) "Mount points" else "Other drives", "Partitions and drives to put in fstab besides /. Choose one in the list to change or remove it. A drive without partitions can be used whole.", items.items, cur) orelse return false;
        cur = pick;
        switch (pick) {
            0 => {
                const has_boot = for (d.mounts) |m| {
                    if (std.mem.eql(u8, m.at, "/boot")) break true;
                } else false;
                if (!existing or has_boot or !needsBoot(d, d.root_fs)) return true;
                _ = try message(ui, "A /boot partition is needed", &.{ui.fmt("dklilo cannot read {s}. Add a mount point at /boot, or go back and choose another filesystem or boot loader.", .{fs_mod.info(d.root_fs).name})}, warn, "Enter or Esc: back");
            },
            1 => try addMount(ui, p, d),
            else => if (pick >= fixed) {
                try editMount(ui, p, d, pick - fixed);
            } else {
                if (try input(ui, "Mount options for /", "A comma-separated list, as in fstab. Leave empty for the usual options. They are tried before anything is copied.", d.root_options orelse "", .{ .validate = optionsOrEmptyError })) |v| {
                    d.root_options = if (v.len == 0) null else v;
                }
            },
        }
    }
}

fn optionsOrEmptyError(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else mounts_mod.optionsError(s);
}

const options_intro = "A comma-separated list, as in fstab; the usual ones are filled in. noatime: reading a file writes nothing. nofail: the system starts even if this drive is missing. ro: read-only.";

/// What was typed, or null when it is the default anyway (so there is nothing to try out).
fn chosenOptions(v: []const u8, at: []const u8, fstype: []const u8) ?[]const u8 {
    return if (v.len == 0 or std.mem.eql(u8, v, mounts_mod.defaultOptions(at, fstype))) null else v;
}

fn editMount(ui: *Ui, p: Probe, d: *Draft, index: usize) !void {
    const m = d.mounts[index];
    const fstype = if (m.format) "" else fstypeOf(p, m.device);
    // Swap gets the usual options only (an answers file can give others).
    const items = [_]Item{ .{ .label = "Change its mount options", .enabled = !mounts_mod.isSwap(m.at) }, .{ .label = "Remove this mount point", .sub = "To change anything else, remove it and add it again." } };
    const pick = try menu(ui, ui.fmt("{s} on {s}", .{ m.at, m.device }), "", &items, 0) orelse return;
    var list: std.ArrayList(answers_mod.Mount) = .empty;
    try list.appendSlice(ui.arena, d.mounts);
    if (pick == 0) {
        const v = try input(ui, ui.fmt("Mount options for {s}", .{m.at}), options_intro, m.options orelse mounts_mod.defaultOptions(m.at, fstype), .{ .validate = optionsOrEmptyError }) orelse return;
        list.items[index].options = chosenOptions(v, m.at, fstype);
    } else _ = list.orderedRemove(index);
    d.mounts = list.items;
}

/// Asks for a partition, a mount point, whether to format it, and options. Esc drops it all.
fn addMount(ui: *Ui, p: Probe, d: *Draft) !void {
    var found: std.ArrayList(Candidate) = .empty;
    var items: std.ArrayList(Item) = .empty;
    for (p.disks) |disk| {
        const bare = disk.whole();
        const volumes: []const Partition = if (bare) |w| try ui.arena.dupe(Partition, &.{w}) else disk.partitions;
        for (volumes) |q| {
            if (!mountable(p, d, disk, q) or findMount(d, q) != null) continue;
            try found.append(ui.arena, .{ .disk = disk, .part = q });
            try items.append(ui.arena, .{
                .label = ui.fmt("{s}  {s}", .{ q.path, fmtSize(ui.arena, q.size) }),
                .detail = ui.fmt("{s}{s}{s}{s}", .{
                    q.fstype orelse if (bare != null) "blank drive" else "no filesystem",
                    if (q.label != null) " \"" else "",
                    q.label orelse "",
                    if (q.label != null) "\"" else "",
                }),
                .sub = ui.fmt("on /dev/{s} {s}", .{ disk.name, disk.model orelse "" }),
            });
        }
    }
    if (found.items.len == 0) {
        _ = try message(ui, "Add a mount point", &.{"There is no other partition that can be used."}, warn, "Enter or Esc: back");
        return;
    }
    const pick = try menu(ui, "Add a mount point", "Which partition?", items.items, 0) orelse return;
    const c = found.items[pick];

    const existing = d.partitioning == .existing;
    // A partition made as "Linux swap" (cfdisk writes only the type) or holding swap space is most likely meant for that.
    const looks_swap = existing and (mounts_mod.isSwapType(c.part.parttype) or std.mem.eql(u8, c.part.fstype orelse "", "swap"));
    var at: []const u8 = if (looks_swap) mounts_mod.swap else "";
    while (true) {
        at = try input(ui, "Mount point", ui.fmt("Where should {s} be mounted? For example /home.{s}", .{ c.part.path, if (existing) " Type swap to use it as swap space." else "" }), at, .{ .validate = mounts_mod.atError }) orelse return;
        var why: ?[]const u8 = null;
        if (mounts_mod.isSwap(at)) {
            if (!existing) why = "Swap can be set up only with existing partitions." else if (c.part.number == 0) why = "A drive without partitions can't be swap: make a partition on it first." else if (isEspType(c.part.parttype)) why = "An EFI System Partition can't be swap.";
        } else for (d.mounts) |m| if (std.mem.eql(u8, m.at, at)) {
            why = ui.fmt("Another partition is already mounted at {s}.", .{at});
        };
        if (p.live_user.len > 0 and mounts_mod.within(at, ui.fmt("/home/{s}", .{p.live_user}))) why = "That is in the live disc's user's home directory, which is removed. Mount /home instead.";
        if (d.root_fs == .zfs) for ([_][]const u8{ "/home", "/var/log", "/var/cache" }) |ds| {
            if (!std.mem.eql(u8, at, ds) and mounts_mod.within(at, ds)) why = ui.fmt("With ZFS, {s} is a dataset that would cover it. Use {s} or another place.", .{ ds, ds });
        };
        if (std.mem.eql(u8, at, "/boot") and d.partitioning != .existing) why = "/boot can be chosen only with existing partitions.";
        if (std.mem.eql(u8, at, "/boot")) {
            if (d.bootloader == .@"systemd-boot") why = "With systemd-boot, /boot is the EFI System Partition.";
            if (!std.mem.eql(u8, c.disk.path, d.disk.?.path)) why = "/boot must be on the disk being installed to, where the boot loader looks.";
        }
        const w = why orelse break;
        _ = try message(ui, "Mount point", &.{w}, warn, "Enter or Esc: back");
    }

    if (mounts_mod.isSwap(at)) return addSwap(ui, d, c);

    const boot = std.mem.eql(u8, at, "/boot");
    const ntfs = mounts_mod.isNtfs(c.part.fstype orelse "");
    const fat = std.mem.eql(u8, c.part.fstype orelse "", "vfat");
    const keep_why: ?[]const u8 = if (!mounts_mod.mayKeep(at))
        "The install puts the new system's files here, so it must be formatted."
    else if (!mounts_mod.keepableFs(c.part.fstype orelse ""))
        "It has no filesystem the installer can mount."
    else if (fat and std.mem.eql(u8, at, "/home"))
        "/home can't be on FAT, which has no file owners."
    else if (ntfs and mounts_mod.systemMount(at))
        "NTFS has no Linux file owners, so the system's own directories can't be on it."
    else
        null;
    // A free-space install changes nothing that is already on the disk.
    const shared_disk = d.partitioning == .@"free-space" and std.mem.eql(u8, c.disk.path, d.disk.?.path);
    const protected = isEspType(c.part.parttype) or shared_disk;
    const choices = [_]Item{
        .{ .label = "Keep what is on it", .sub = keep_why orelse "Nothing on it is erased.", .enabled = keep_why == null },
        .{ .label = "Format it", .sub = if (shared_disk) "A free-space install changes nothing on this disk." else if (protected) "An EFI System Partition is not formatted here." else if (c.part.number == 0) "It gets one partition. Everything on the drive is lost." else "Everything on it is lost.", .sub_attr = warn, .enabled = !protected },
    };
    const how = try menu(ui, ui.fmt("{s} on {s}", .{ at, c.part.path }), "", &choices, if (keep_why == null) 0 else 1) orelse return;

    var mount: answers_mod.Mount = .{ .device = c.part.path, .at = at, .format = how == 1 };
    if (mount.format) {
        var fss: std.ArrayList(Item) = .empty;
        for (fs_mod.all) |f| {
            // The running system mounts these, and loads a module itself.
            const bc: fs_mod.BootCheck = .{ .readable = !boot or bl_mod.canReadRoot(d.bootloader, f), .loader = bl_mod.info(d.bootloader).name, .initramfs = true };
            switch (try fs_mod.availability(ui.arena, f, p.tools, p.kernel_builtin, bc)) {
                .ok => try fss.append(ui.arena, .{ .label = fs_mod.info(f).title }),
                .unusable => |why| try fss.append(ui.arena, .{ .label = fs_mod.info(f).title, .sub = why, .sub_attr = warn, .enabled = false }),
            }
        }
        const f = try menu(ui, "Filesystem", ui.fmt("What should {s} be formatted as?", .{c.part.path}), fss.items, 0) orelse return;
        mount.fs = fs_mod.all[f];
    }
    const o = try input(ui, ui.fmt("Mount options for {s}", .{at}), options_intro, mounts_mod.defaultOptions(at, if (mount.format) "" else c.part.fstype orelse ""), .{ .validate = optionsOrEmptyError }) orelse return;
    mount.options = chosenOptions(o, at, if (mount.format) "" else c.part.fstype orelse "");

    var list: std.ArrayList(answers_mod.Mount) = .empty;
    try list.appendSlice(ui.arena, d.mounts);
    try list.append(ui.arena, mount);
    std.mem.sort(answers_mod.Mount, list.items, {}, mounts_mod.before);
    d.mounts = list.items;
}

/// The rest of `addMount` for swap: keep the swap space that is there, or make it with mkswap. No filesystem or options.
fn addSwap(ui: *Ui, d: *Draft, c: Candidate) !void {
    const has_swap = std.mem.eql(u8, c.part.fstype orelse "", "swap");
    const choices = [_]Item{
        .{ .label = "Keep the swap space on it", .sub = if (has_swap) "It is used as it is." else "It holds no swap space yet (a partition type alone is not enough).", .enabled = has_swap },
        .{ .label = "Format it as swap", .sub = "mkswap: everything on it is lost.", .sub_attr = warn },
    };
    const how = try menu(ui, ui.fmt("swap on {s}", .{c.part.path}), "", &choices, if (has_swap) 0 else 1) orelse return;
    var list: std.ArrayList(answers_mod.Mount) = .empty;
    try list.appendSlice(ui.arena, d.mounts);
    try list.append(ui.arena, .{ .device = c.part.path, .at = mounts_mod.swap, .format = how == 1 });
    std.mem.sort(answers_mod.Mount, list.items, {}, mounts_mod.before);
    d.mounts = list.items;
}

/// Root's password: two fields on one screen.
fn screenRootPassword(ui: *Ui, d: *Draft) !bool {
    var f = [_]Field{
        .{ .label = "Password", .secret = true, .text = d.root_pw, .validate = nonEmpty },
        .{ .label = "Confirm", .secret = true, .text = d.root_pw, .same_as = 0, .mismatch = "The two passwords don't match." },
    };
    if (!try form(ui, "Root password", "Password of the root account. It can't be empty.", &f, null)) return false;
    d.root_pw = f[0].text;
    return true;
}

/// One user as the form edits it.
const UserEntry = struct { name: []const u8, pw: []const u8, admin: bool };

/// The name, password and administrator box of one user, on one screen. Null for Esc. `others` are the names of
/// the other users being made.
fn userForm(ui: *Ui, p: Probe, title: []const u8, start: UserEntry, others: []const []const u8) !?UserEntry {
    var f = [_]Field{
        .{ .label = "Name", .text = start.name, .validate = userError },
        .{ .label = "Password", .secret = true, .text = start.pw, .validate = nonEmpty },
        .{ .label = "Confirm", .secret = true, .text = start.pw, .same_as = 1, .mismatch = "The two passwords don't match." },
        .{ .label = "Administrator (can use sudo)", .check = true, .checked = start.admin },
    };
    const intro = "An administrator is in the wheel group and can use sudo. Every user is also in the video, render and other device groups.";
    while (true) {
        if (!try form(ui, title, intro, &f, null)) return null;
        const name = f[0].text;
        var other = false;
        for (others) |o| if (std.mem.eql(u8, o, name)) {
            other = true;
        };
        if (other) {
            _ = try message(ui, title, &.{ui.fmt("There is already a user {s} here. Choose another name.", .{name})}, warn, "Enter: back");
        } else if (plan_mod.userTaken(p, name)) {
            _ = try message(ui, title, &.{ui.fmt("The system already has an account or group named {s}. Choose another name.", .{name})}, warn, "Enter: back");
        } else return .{ .name = name, .pw = f[1].text, .admin = f[3].checked };
    }
}

/// The names of all users but number `skip` (0 is the first user, then the others in order).
fn otherUserNames(ui: *Ui, d: *const Draft, skip: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (skip != 0 and d.user.len > 0) try out.append(ui.arena, d.user);
    for (d.extra_users, 1..) |u, i| if (i != skip) try out.append(ui.arena, u.name);
    return out.items;
}

/// The first user, and a list to add more users to, change or remove them. True to go on.
fn screenUsers(ui: *Ui, p: Probe, d: *Draft) !bool {
    if (d.user.len == 0) {
        const e = try userForm(ui, p, "First user", .{ .name = "", .pw = "", .admin = true }, &.{}) orelse return false;
        d.user = e.name;
        d.user_pw = e.pw;
        d.user_admin = e.admin;
    }
    while (true) {
        var items: std.ArrayList(Item) = .empty;
        try items.append(ui.arena, .{ .label = d.user, .detail = if (d.user_admin) "administrator" else "standard user" });
        for (d.extra_users) |u| try items.append(ui.arena, .{ .label = u.name, .detail = if (u.admin) "administrator" else "standard user" });
        try items.append(ui.arena, .{ .label = "Add another user", .detail = "" });
        try items.append(ui.arena, .{ .label = "Continue", .detail = "" });
        const pick = try menu(ui, "Users", "Enter on a user changes it. Continue when the list is right.", items.items, items.items.len - 1) orelse return false;
        const n = d.extra_users.len;
        if (pick == 0) {
            const e = try userForm(ui, p, "First user", .{ .name = d.user, .pw = d.user_pw, .admin = d.user_admin }, try otherUserNames(ui, d, 0)) orelse continue;
            d.user = e.name;
            d.user_pw = e.pw;
            d.user_admin = e.admin;
        } else if (pick <= n) {
            const u = d.extra_users[pick - 1];
            const act = [_]Item{ .{ .label = "Change" }, .{ .label = "Remove" }, .{ .label = "Back" } };
            const what = try menu(ui, u.name, "", &act, 0) orelse continue;
            var list: std.ArrayList(answers_mod.ExtraUser) = .empty;
            try list.appendSlice(ui.arena, d.extra_users);
            if (what == 1) {
                _ = list.orderedRemove(pick - 1);
            } else if (what == 0) {
                const e = try userForm(ui, p, u.name, .{ .name = u.name, .pw = u.pw.plain, .admin = u.admin }, try otherUserNames(ui, d, pick)) orelse continue;
                list.items[pick - 1] = .{ .name = e.name, .pw = .{ .plain = e.pw }, .admin = e.admin };
            } else continue;
            d.extra_users = list.items;
        } else if (pick == n + 1) {
            const e = try userForm(ui, p, "Another user", .{ .name = "", .pw = "", .admin = false }, try otherUserNames(ui, d, n + 1)) orelse continue;
            var list: std.ArrayList(answers_mod.ExtraUser) = .empty;
            try list.appendSlice(ui.arena, d.extra_users);
            try list.append(ui.arena, .{ .name = e.name, .pw = .{ .plain = e.pw }, .admin = e.admin });
            d.extra_users = list.items;
        } else return true;
    }
}

/// Offers the block devices that might hold a repository (never the target
/// disk); the chosen one is mounted read-only at /mnt/cdrom. True to go on
/// (with or without a repository), false for Esc.
fn screenRepoPick(ui: *Ui, p: *Probe, env: Env, d: *Draft) !bool {
    _ = env;
    const cands = try probe_mod.repoCandidates(ui.arena, p.*, if (d.disk) |dk| dk.name else "");
    const online = liveOnline(ui);
    while (true) {
        var items: std.ArrayList(Item) = .empty;
        try items.append(ui.arena, .{ .label = "No extra packages", .detail = "install the system as it is" });
        // A repository already found (--repo, or a mounted disc) comes first.
        const have: usize = if (p.repo != null) 1 else 0;
        if (p.repo) |r| try items.append(ui.arena, .{ .label = ui.fmt("Use {s}", .{r.root}), .detail = "the repository already mounted" });
        for (cands) |c| {
            try items.append(ui.arena, .{
                .label = c.path,
                .detail = ui.fmt("{s}  {s}  {s}", .{ c.fstype, c.label orelse "", fmtSize(ui.arena, c.size) }),
            });
        }
        try items.append(ui.arena, .{
            .label = "Online repositories",
            .detail = if (online) "the live system's own repositories, over the network" else "needs a network connection on the live system (set it up on the network screen)",
            .enabled = online,
        });
        const pick = try menu(ui, "Package source", "Extra packages, and an upgrade of the installed system, come from a repository: a disc or USB stick (apks/<arch>/ with a signed index, mounted read-only at " ++ probe_mod.repo_mount_point ++ "), or the live system's own repositories when it is online. The target disk is never offered.", items.items, 0) orelse return false;
        if (pick == 0) {
            dropRepo(ui, p, d);
            d.online = false;
            d.upgrade = false;
            d.packages = &.{};
            return true;
        }
        if (have == 1 and pick == 1) {
            d.online = false;
            return true;
        }
        if (pick == items.items.len - 1) {
            dropRepo(ui, p, d);
            d.online = true;
            d.keep_repo = false;
            d.trust_medium_key = false;
            return true;
        }
        dropRepo(ui, p, d);
        d.online = false;
        const c = cands[pick - 1 - have];
        if (mountRepo(ui, p, c.path, c.fstype)) |why| {
            _ = try message(ui, "Package source", &.{ui.fmt("{s}: {s}", .{ c.path, why })}, warn, "Enter: back");
            continue;
        }
        return true;
    }
}

/// Lets go of a repository these screens mounted, and of what was chosen from it. One the
/// installer was started with stays.
fn dropRepo(ui: *Ui, p: *Probe, d: *Draft) void {
    const repo = p.repo orelse return;
    if (repo.mounted_dev == null) return;
    if (ui.io) |io| _ = std.process.run(ui.arena, io, .{ .argv = &.{ "umount", repo.root } }) catch {};
    p.repo = null;
    d.packages = &.{};
    d.keep_repo = false;
    d.trust_medium_key = false;
    d.upgrade = false;
}

/// The live system has a network route, so its own repositories can be tried.
fn liveOnline(ui: *Ui) bool {
    const io = ui.io orelse return false;
    return probe_mod.liveOnline(ui.arena, io);
}

/// Where a disc or stick with a key file is mounted; not the repository's mount point, which
/// it would hide.
const key_mount_point = "/mnt/dkinstall-keys";

/// Mounts `dev` read-only and looks for a repository on it. Returns why not,
/// or null with `p.repo` set.
fn mountDevice(ui: *Ui, dev: []const u8, fstype: ?[]const u8, mp: []const u8) ?[]const u8 {
    const io = ui.io orelse return "can't mount here";
    Io.Dir.cwd().createDirPath(io, mp) catch {};
    const argv = probe_mod.mediumMountArgv(ui.arena, fstype, "ro", dev, mp) catch return "out of memory";
    const r = std.process.run(ui.arena, io, .{ .argv = argv }) catch return "mount could not run";
    if (!r.term.success()) return ui.fmt("mount failed: {s}", .{std.mem.trim(u8, r.stderr, " \n")});
    return null;
}

fn mountRepo(ui: *Ui, p: *Probe, dev: []const u8, fstype: []const u8) ?[]const u8 {
    const mp = probe_mod.repo_mount_point;
    if (mountDevice(ui, dev, fstype, mp)) |why| return why;
    const io = ui.io.?;
    const repo = probe_mod.repoAt(ui.arena, io, mp, probe_mod.repoArch()) catch null;
    if (repo) |rp| {
        var rr = rp;
        rr.mounted_dev = dev;
        p.repo = rr;
        return null;
    }
    _ = std.process.run(ui.arena, io, .{ .argv = &.{ "umount", mp } }) catch {};
    return ui.fmt("no apks/{s}/ with an index on it", .{probe_mod.repoArch()});
}

fn packageError(s: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, s, " \t,");
    while (it.next()) |t| if (!answers_mod.validPackageName(t)) return "Not a valid package name (letters, digits and . _ + -; not starting with -).";
    return null;
}

/// "Packages and upgrade": the sets from the medium to tick, other packages by name, and whether to
/// upgrade the installed system. `repo` is null for the online source. Nothing ticked: nothing done.
fn screenPackages(ui: *Ui, repo: ?probe_mod.Repo, d: *Draft) !bool {
    // Online (or no medium): the sets published next to the live system's repository, packages-sets.txt; else the medium's own.
    const sets: []const probe_mod.PackageSet = if (d.online or repo == null)
        (if (ui.io) |io| probe_mod.onlineSets(ui.arena, io) else &.{})
    else
        repo.?.sets;
    const title = if (d.online or repo == null) "Packages and upgrade (online)" else ui.fmt("Packages and upgrade from {s}", .{repo.?.root});
    const ticked = try ui.arena.alloc(bool, sets.len);
    // A set stays ticked when this screen is come back to.
    for (sets, ticked) |set, *t| {
        t.* = set.packages.len > 0;
        for (set.packages) |want| {
            const chosen = for (d.packages) |have| {
                if (std.mem.eql(u8, have, want)) break true;
            } else false;
            if (!chosen) t.* = false;
        }
    }
    // What was typed: the chosen packages that no ticked set accounts for.
    var extra: std.ArrayList([]const u8) = .empty;
    for (d.packages) |have| {
        const in_set = for (sets, ticked) |set, t| {
            if (!t) continue;
            const hit = for (set.packages) |w| {
                if (std.mem.eql(u8, w, have)) break true;
            } else false;
            if (hit) break true;
        } else false;
        if (!in_set) try extra.append(ui.arena, have);
    }
    var upgrade = d.upgrade;
    var cur: usize = 0;
    var top: usize = 0;
    while (true) {
        var items: std.ArrayList(Item) = .empty;
        for (sets, 0..) |set, i| {
            try items.append(ui.arena, .{
                .label = ui.fmt("[{c}] {s}", .{ @as(u8, if (ticked[i]) 'x' else ' '), set.name }),
                .detail = set.description,
            });
        }
        const typed = try std.mem.join(ui.arena, " ", extra.items);
        try items.append(ui.arena, .{ .label = "Other packages by name...", .detail = if (typed.len > 0) typed else "type package names" });
        try items.append(ui.arena, .{
            .label = ui.fmt("[{c}] Upgrade the installed system", .{@as(u8, if (upgrade) 'x' else ' ')}),
            .detail = "bring everything the image installed up to this repository's versions, before adding packages",
        });
        try items.append(ui.arena, .{ .label = "Done", .detail = "nothing ticked: no extra packages and no upgrade" });
        const pick = try tickMenu(ui, title, "Space ticks or unticks (Enter works too). Choose Done when finished.", items.items, cur, &top) orelse return false;
        cur = pick;
        if (pick < sets.len) {
            ticked[pick] = !ticked[pick];
            continue;
        }
        if (pick == sets.len) {
            const v = try input(ui, "Other packages", "Package names, separated by spaces. Leave empty for none.", typed, .{ .validate = packageError }) orelse continue;
            extra.clearRetainingCapacity();
            var it = std.mem.tokenizeAny(u8, v, " \t,");
            while (it.next()) |t| try extra.append(ui.arena, t);
            continue;
        }
        if (pick == sets.len + 1) {
            upgrade = !upgrade;
            continue;
        }
        var list: std.ArrayList([]const u8) = .empty;
        for (sets, 0..) |set, i| if (ticked[i]) try list.appendSlice(ui.arena, set.packages);
        try list.appendSlice(ui.arena, extra.items);
        d.packages = list.items;
        d.upgrade = upgrade;
        if (list.items.len == 0 and !upgrade) return true;
        if (repo) |r| if (!d.online) {
            if (!try screenTrustKey(ui, r, d)) continue;
            if (try screenKeepRepo(ui, d)) return true;
            continue;
        };
        return true;
    }
}

/// Asks before using a key only the medium vouches for. False: don't (back to the packages).
fn screenTrustKey(ui: *Ui, repo: probe_mod.Repo, d: *Draft) !bool {
    d.trust_medium_key = false;
    if (repo.keys.len == 0 or repo.keys_trusted) return true;
    const digest = if (ui.io) |io| probe_mod.keyDigest(ui.arena, io, repo.keys[0]) else "(unreadable)";
    const intro = ui.fmt("This repository is signed with a key the system does not already trust, so only the medium itself vouches for its packages, and their scripts run as root. Use it only if you know where the medium came from. {d} key(s); the first: {s} SHA-256 {s}", .{ repo.keys.len, repo.keys[0], digest });
    const ok = try yesNo(ui, "Unknown signing key", intro, "trust this medium's key", "go back (choose no packages to skip)", false) orelse return false;
    d.trust_medium_key = ok;
    return ok;
}

fn screenKeepRepo(ui: *Ui, d: *Draft) !bool {
    const items = [_]Item{
        .{ .label = "No", .detail = "leave /etc/apk/repositories alone" },
        .{ .label = "Yes", .detail = "add it, commented out, with an explanation" },
    };
    const pick = try menu(ui, "Keep this repository in the installed system?", "The packages are installed offline from the medium. If you keep the repository, the installed system gets a commented-out line for it in /etc/apk/repositories, for use when the medium is mounted again.", &items, if (d.keep_repo) 1 else 0) orelse return false;
    d.keep_repo = pick == 1;
    return true;
}

/// Whether every word of `filter` (case ignored) is somewhere in `zone`: "new york" finds America/New_York.
fn zoneMatches(zone: []const u8, filter: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, filter, " _");
    while (words.next()) |w| if (std.ascii.findIgnoreCase(zone, w) == null) return false;
    return true;
}

/// Pick a time zone from `zones`: a list with a scroll bar, narrowed as the person types. Enter picks the
/// highlighted zone; null for Esc.
fn zonePicker(ui: *Ui, zones: []const []const u8, initial: []const u8) !?[]const u8 {
    var filter: std.ArrayList(u8) = .empty;
    var matches: std.ArrayList([]const u8) = .empty;
    var cur: usize = 0;
    var top: usize = 0;
    var refilter = true;
    while (true) {
        if (refilter) {
            matches.clearRetainingCapacity();
            for (zones) |z| if (zoneMatches(z, filter.items)) try matches.append(ui.arena, z);
            // With no filter, start on the zone that is set now.
            cur = 0;
            if (filter.items.len == 0) for (matches.items, 0..) |z, i| if (std.mem.eql(u8, z, initial)) {
                cur = i;
            };
            top = 0;
            refilter = false;
        }
        const r = ui.frame("Timezone", "Type to search   Up/Down, PgUp/PgDn: move   Enter: choose   Esc: back");
        var y = r.y;
        _ = ui.screen.text(r.x, y, "Type part of a name, for example berlin or new york. Enter picks the highlighted zone.", normal, @intCast(r.w));
        y += 2;
        ui.screen.fill(r.x, y, r.w, 1, selected);
        const label = ui.fmt("Search: {s}", .{filter.items});
        const n = ui.screen.text(r.x + 1, y, label, selected, @intCast(@max(1, r.w - 2)));
        ui.screen.cursor = .{ .x = @intCast(r.x + 1 + @as(i32, @intCast(n))), .y = @intCast(y) };
        y += 1;
        _ = ui.screen.text(r.x + 1, y, ui.fmt("{d} of {d} zones", .{ matches.items.len, zones.len }), dim, @intCast(@max(1, r.w - 2)));
        y += 2;
        const rows: usize = @intCast(@max(1, r.y + r.h - y));
        if (cur < top) top = cur;
        if (cur >= top + rows) top = cur + 1 - rows;
        const bar_x = r.x + r.w - 1;
        var i: usize = 0;
        while (i < rows and top + i < matches.items.len) : (i += 1) {
            const is_cur = top + i == cur;
            const a = if (is_cur) selected else normal;
            const ry = y + @as(i32, @intCast(i));
            ui.screen.fill(r.x, ry, r.w - 1, 1, a);
            _ = ui.screen.text(r.x + 1, ry, matches.items[top + i], a, @intCast(@max(1, r.w - 3)));
        }
        if (matches.items.len == 0) _ = ui.screen.text(r.x + 1, y, "No zone matches.", warn, @intCast(@max(1, r.w - 2)));
        // The scroll bar: a track the height of the list, with a thumb sized and placed by what is in view.
        if (matches.items.len > rows) {
            const total = matches.items.len;
            const thumb = @max(1, rows * rows / total);
            const pos = if (total == rows) 0 else top * (rows - thumb) / (total - rows);
            var k: usize = 0;
            while (k < rows) : (k += 1) {
                const on = k >= pos and k < pos + thumb;
                _ = ui.screen.text(bar_x, y + @as(i32, @intCast(k)), if (on) "#" else "|", if (on) normal else dim, 1);
            }
        }

        switch (try ui.key()) {
            .char => |c| {
                if (c < 0x20 or c > 0x7e) continue;
                try filter.append(ui.arena, @intCast(c));
                refilter = true;
            },
            .backspace => if (filter.items.len > 0) {
                _ = filter.pop();
                refilter = true;
            },
            .up => if (cur > 0) {
                cur -= 1;
            },
            .down => if (cur + 1 < matches.items.len) {
                cur += 1;
            },
            .page_up => cur -|= rows,
            .page_down => cur = @min(cur + rows, matches.items.len -| 1),
            .home => cur = 0,
            .end => cur = matches.items.len -| 1,
            .enter => if (matches.items.len > 0) return matches.items[cur],
            .esc => return null,
            else => {},
        }
    }
}

/// True when the image has zoneinfo and no such zone in it (one without zoneinfo accepts any
/// valid name).
fn zoneMissing(ui: *Ui, zone: []const u8) bool {
    const io = ui.io orelse return false;
    return !probe_mod.zoneUsable(ui.arena, io, probe_mod.imageRoot(io), zone);
}

// ---- services, ssh, other

fn ipError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validCidr(s)) null else "Not an address with prefix, for example 192.168.1.5/24 or 2001:db8::5/64.";
}

fn optIpError(s: []const u8) ?[]const u8 {
    if (s.len == 0) return null;
    return if (answers_mod.validIp(s)) null else "Not an IP address.";
}

/// Public resolvers shown under the DNS field. Only ones that answer plain DNS; checked against each provider's own
/// pages in December 2026.
const public_dns = [_][]const u8{
    "Public DNS servers (IPv4)",
    "Google                    8.8.8.8          8.8.4.4",
    "Cloudflare                1.1.1.1          1.0.0.1",
    "Cloudflare, no malware    1.1.1.2          1.0.0.2",
    "Quad9, no malware         9.9.9.9          149.112.112.112",
    "OpenDNS                   208.67.222.222   208.67.220.220",
    "AdGuard, no ads           94.140.14.14     94.140.15.15",
    "AdGuard, unfiltered       94.140.14.140    94.140.14.141",
    "DNS.SB, no logging        185.222.222.222  45.11.45.11",
    "CleanBrowsing, security   185.228.168.9    185.228.169.9",
    "Control D, unfiltered     76.76.2.0        76.76.10.0",
    "",
    "The same ones over IPv6",
    "Google                    2001:4860:4860::8888  2001:4860:4860::8844",
    "Cloudflare                2606:4700:4700::1111  2606:4700:4700::1001",
    "Cloudflare, no malware    2606:4700:4700::1112  2606:4700:4700::1002",
    "Quad9, no malware         2620:fe::fe           2620:fe::9",
    "OpenDNS                   2620:119:35::35       2620:119:53::53",
    "AdGuard, no ads           2a10:50c0::ad1:ff     2a10:50c0::ad2:ff",
    "AdGuard, unfiltered       2a10:50c0::1:ff       2a10:50c0::2:ff",
    "DNS.SB, no logging        2a09::                2a11::",
    "CleanBrowsing, security   2a0d:2a00:1::2        2a0d:2a00:2::2",
    "Control D, unfiltered     2606:1a40::           2606:1a40:1::",
};

test "every listed public DNS address is one the field accepts" {
    var rows: usize = 0;
    for (public_dns) |line| {
        try std.testing.expect(line.len <= 74);
        if (line.len < 27 or line[25] != ' ') continue;
        var it = std.mem.tokenizeScalar(u8, line[26..], ' ');
        while (it.next()) |address| try std.testing.expectEqual(@as(?[]const u8, null), dnsError(address));
        rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 20), rows);
}

fn dnsError(s: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, s, " \t,");
    while (it.next()) |t| if (!answers_mod.validIp(t)) return "Not a list of IP addresses (separated by spaces or commas).";
    return null;
}

fn ssidError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validSsid(s)) null else "1-32 printable characters, no backslash or double quote.";
}

fn pskError(s: []const u8) ?[]const u8 {
    return if (answers_mod.validPsk(s)) null else "8-63 printable characters, no backslash or double quote.";
}

/// SSIDs in range, from nmcli or iw on the live system; empty if neither works.
fn scanWifi(ui: *Ui, p: Probe) ![]const []const u8 {
    const io = ui.io orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    if (std.process.run(ui.arena, io, .{
        .argv = // Unescaped: otherwise a `:` in a name comes out as `\:`.
        &.{ "nmcli", "--escape", "no", "-t", "-f", "SSID", "device", "wifi", "list" },
    })) |r| {
        if (r.term.success()) {
            var it = std.mem.splitScalar(u8, r.stdout, '\n');
            while (it.next()) |l| if (l.len > 0 and answers_mod.validSsid(l)) try addUnique(ui, &out, l);
            return out.items;
        }
    } else |_| {}
    for (p.net_ifaces) |ifc| {
        if (!ifc.wireless) continue;
        const r = std.process.run(ui.arena, io, .{ .argv = &.{ "iw", "dev", ifc.name, "scan" } }) catch continue;
        var it = std.mem.splitScalar(u8, r.stdout, '\n');
        while (it.next()) |l| {
            const t = std.mem.trim(u8, l, " \t");
            if (std.mem.startsWith(u8, t, "SSID: ") and answers_mod.validSsid(t[6..])) try addUnique(ui, &out, t[6..]);
        }
    }
    return out.items;
}

fn addUnique(ui: *Ui, list: *std.ArrayList([]const u8), s: []const u8) !void {
    for (list.items) |x| if (std.mem.eql(u8, x, s)) return;
    try list.append(ui.arena, s);
}

/// Tries the connection on the live system. Returns the result line. The passphrase goes to
/// NetworkManager in a root-only connection file: a command line can be read by any user. The
/// file is in /run; after a success the live session stays connected.
fn testWifi(ui: *Ui, wf: answers_mod.Wifi) []const u8 {
    const io = ui.io orelse return "can't test here";
    const id = "dk-wifi-test";
    const dir = "/run/NetworkManager/system-connections";
    const path = dir ++ "/" ++ id ++ ".nmconnection";
    const text = plan_mod.wifiKeyfile(ui.arena, id, "6b2f0c3e-8d1a-4a57-9c2e-1f4b7a9d0e31", wf, &.{}, null) catch return "out of memory";
    Io.Dir.cwd().createDirPath(io, dir) catch return "can't write the test connection; not tested.";
    Io.Dir.cwd().deleteFile(io, path) catch {};
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text, .flags = .{ .permissions = .fromMode(0o600) } }) catch return "can't write the test connection; not tested.";
    const steps = [_][]const []const u8{ &.{ "nmcli", "connection", "load", path }, &.{ "nmcli", "connection", "up", "id", id } };
    for (steps) |argv| {
        const r = std.process.run(ui.arena, io, .{ .argv = argv }) catch {
            Io.Dir.cwd().deleteFile(io, path) catch {};
            return "nmcli is not available on the live system; not tested.";
        };
        if (!r.term.success()) {
            _ = std.process.run(ui.arena, io, .{ .argv = &.{ "nmcli", "connection", "delete", "id", id } }) catch {};
            Io.Dir.cwd().deleteFile(io, path) catch {};
            return ui.fmt("Failed: {s}", .{std.mem.trim(u8, if (r.stderr.len > 0) r.stderr else r.stdout, " \n")});
        }
    }
    return "Connected. The live session stays connected until it is restarted.";
}

/// The network screens: how (guided, copy the live connection, manual, skip),
/// then for guided a list of the interfaces found, to set up one at a time, and
/// DNS. Esc goes back a step; the first Esc leaves.
fn screenNetwork(ui: *Ui, p: *Probe, d: *Draft) !bool {
    // Coming back keeps what was chosen before (guided only; the other modes have nothing to keep).
    var net: answers_mod.Network = if (d.network) |n| (if (n.mode == .guided) n else .{}) else .{};
    var ifaces: std.ArrayList(answers_mod.Iface) = .empty;
    try ifaces.appendSlice(ui.arena, net.ifaces);
    var hub_cur: usize = 0;
    var step: usize = 0;
    while (true) {
        switch (step) {
            0 => {
                var items: std.ArrayList(Item) = .empty;
                var map: std.ArrayList(u8) = .empty; // item -> 0 guided 1 copy 2 manual 3 shell 4 skip
                try items.append(ui.arena, .{ .label = "Guided (DHCP/static/WiFi)", .detail = "choose per interface, DNS and WiFi" });
                try map.append(ui.arena, 0);
                if (p.net_stack == .networkmanager and p.live_connections.len > 0) {
                    try items.append(ui.arena, .{ .label = "Copy the live session's connection", .detail = "the one you set up in this live session" });
                    try map.append(ui.arena, 1);
                }
                try items.append(ui.arena, .{ .label = "Manual: configure nothing, network services off", .detail = "set it up after the first boot" });
                try map.append(ui.arena, 2);
                try items.append(ui.arena, .{ .label = "Manual: configure by hand now", .detail = "a shell in the new system during the install" });
                try map.append(ui.arena, 3);
                try items.append(ui.arena, .{ .label = "Skip: as the image has it", .detail = "DHCP on wired interfaces by the system's own default" });
                try map.append(ui.arena, 4);
                const stack_name = switch (p.net_stack) {
                    .networkmanager => "NetworkManager",
                    .dhcpcd => "dhcpcd and wpa_supplicant",
                    .none => "none",
                };
                const pick = try menu(ui, "Network", ui.fmt("The new system uses {s}. How do you want to set up its network?", .{stack_name}), items.items, 0) orelse return false;
                switch (map.items[pick]) {
                    0 => {
                        net.mode = .guided;
                        step = 1;
                    },
                    1 => {
                        var ci: std.ArrayList(Item) = .empty;
                        for (p.live_connections) |c| try ci.append(ui.arena, .{ .label = c });
                        const cp = try menu(ui, "Live connection", "Choose the connection to copy to the new system.", ci.items, 0) orelse continue;
                        net = .{ .mode = .copy, .copy = p.live_connections[cp] };
                        d.network = net;
                        return true;
                    },
                    2 => {
                        d.network = .{ .mode = .manual };
                        return true;
                    },
                    3 => {
                        d.network = .{ .mode = .@"manual-shell" };
                        return true;
                    },
                    else => {
                        d.network = null;
                        return true;
                    },
                }
            },
            else => {
                // The hub: every interface found, with what it is set to. Pick one to change
                // just that one. What was chosen stays (it is kept in `net`, and in the draft
                // once you leave with Done), so coming back shows it again.
                var items: std.ArrayList(Item) = .empty;
                for (p.net_ifaces) |ifc| {
                    const label = if (ifc.wireless) ui.fmt("{s} (WiFi)", .{ifc.name}) else ifc.name;
                    try items.append(ui.arena, .{ .label = label, .detail = ifaceSummary(ui, net, ifaces.items, ifc) });
                }
                const dns_idx = items.items.len;
                const dns_detail = if (net.dns.len == 0 and net.search == null) "from DHCP" else ui.fmt("{s}{s}{s}", .{ try std.mem.join(ui.arena, " ", net.dns), if (net.dns.len > 0 and net.search != null) ", search " else if (net.search != null) "search " else "", net.search orelse "" });
                try items.append(ui.arena, .{ .label = "DNS servers and search domain", .detail = dns_detail });
                try items.append(ui.arena, .{ .label = "Done", .detail = "keep these settings" });
                const prompt = if (p.net_ifaces.len == 0)
                    "No network interface was found. Interfaces you don't list keep the system's default (DHCP)."
                else
                    "Pick an interface to set it up. Interfaces you don't touch keep the system's default (DHCP).";
                const pick = try menu(ui, "Network interfaces", prompt, items.items, hub_cur) orelse {
                    step = 0;
                    continue;
                };
                hub_cur = pick;
                if (pick == items.items.len - 1) {
                    net.ifaces = ifaces.items;
                    // DNS needs something to apply to.
                    if (net.ifaces.len == 0 and net.wifi == null) {
                        net.dns = &.{};
                        net.search = null;
                    }
                    d.network = net;
                    return true;
                }
                if (pick == dns_idx) {
                    const joined = try std.mem.join(ui.arena, " ", net.dns);
                    const v = try input(ui, "DNS servers", "DNS servers for the interfaces you set up, IPv4 or IPv6, all on this line, separated by a space or comma (e.g. 8.8.8.8 8.8.4.4). Leave empty to take them from DHCP.", joined, .{ .validate = dnsError, .below = &public_dns }) orelse continue;
                    const sd = try input(ui, "Search domain", "DNS search domain. Leave empty for none.", net.search orelse "", .{ .validate = domainError }) orelse continue;
                    var list: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.tokenizeAny(u8, v, " \t,");
                    while (it.next()) |t| try list.append(ui.arena, t);
                    net.dns = list.items;
                    net.search = if (sd.len == 0) null else sd;
                    if (list.items.len > 0 or net.search != null) {
                        // Settings apply to interfaces that have a file; make sure something does.
                        if (ifaces.items.len == 0 and net.wifi == null) {
                            for (p.net_ifaces) |ifc| if (!ifc.wireless) try setIface(ui, &ifaces, .{ .name = ifc.name, .kind = .dhcp });
                        }
                    }
                    continue;
                }
                const ifc = p.net_ifaces[pick];
                if (ifc.wireless) {
                    try wifiScreen(ui, p, &net);
                } else {
                    try wiredScreen(ui, &ifaces, ifc.name);
                }
            },
        }
    }
}

/// The services as the image wants them, for when the list was never opened.
fn serviceStates(ui: *Ui, p: Probe) ![]bool {
    const on = try ui.arena.alloc(bool, p.services.len);
    for (p.services, on) |sv, *o| o.* = sv.wanted();
    return on;
}

/// What an interface is set to, for the hub.
fn ifaceSummary(ui: *Ui, net: answers_mod.Network, ifaces: []const answers_mod.Iface, ifc: probe_mod.NetIface) []const u8 {
    if (ifc.wireless) {
        if (net.wifi) |w| return ui.fmt("WiFi: {s}", .{w.ssid});
    }
    for (ifaces) |c| if (std.mem.eql(u8, c.name, ifc.name)) return switch (c.kind) {
        .dhcp => "DHCP",
        .disabled => "disabled",
        .static => ui.fmt("static {s}{s}{s}", .{ c.address orelse "?", if (c.gateway != null) " via " else "", c.gateway orelse "" }),
    };
    return if (ifc.wireless) "not set up" else "default (DHCP)";
}

/// Adds or replaces the entry for `new.name`.
fn setIface(ui: *Ui, list: *std.ArrayList(answers_mod.Iface), new: answers_mod.Iface) !void {
    for (list.items) |*c| if (std.mem.eql(u8, c.name, new.name)) {
        c.* = new;
        return;
    };
    try list.append(ui.arena, new);
}

fn dropIface(list: *std.ArrayList(answers_mod.Iface), name: []const u8) void {
    for (list.items, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) {
        _ = list.orderedRemove(i);
        return;
    };
}

/// One wired interface: DHCP, static, disabled, or back to the default. Esc changes nothing.
fn wiredScreen(ui: *Ui, ifaces: *std.ArrayList(answers_mod.Iface), name: []const u8) !void {
    var cur: ?answers_mod.Iface = null;
    for (ifaces.items) |c| if (std.mem.eql(u8, c.name, name)) {
        cur = c;
    };
    const items = [_]Item{
        .{ .label = "DHCP", .detail = "automatic" },
        .{ .label = "Static", .detail = "address, gateway" },
        .{ .label = "Disabled", .detail = "not brought up" },
        .{ .label = "Default", .detail = "no setting of its own" },
    };
    const start: usize = if (cur) |c| switch (c.kind) {
        .dhcp => 0,
        .static => 1,
        .disabled => 2,
    } else 0;
    const pick = try menu(ui, ui.fmt("Interface {s}", .{name}), "How should this interface get its address?", &items, start) orelse return;
    switch (pick) {
        0 => try setIface(ui, ifaces, .{ .name = name, .kind = .dhcp }),
        2 => try setIface(ui, ifaces, .{ .name = name, .kind = .disabled }),
        3 => dropIface(ifaces, name),
        else => {
            const old_addr = if (cur) |c| c.address orelse "" else "";
            const old_gw = if (cur) |c| c.gateway orelse "" else "";
            const addr = try input(ui, ui.fmt("{s}: address", .{name}), "Address and prefix length, IPv4 or IPv6, for example 192.168.1.5/24.", old_addr, .{ .validate = ipError }) orelse return;
            const gw = try input(ui, ui.fmt("{s}: gateway", .{name}), "Default gateway (same family as the address). Leave empty for none.", old_gw, .{ .validate = optIpError }) orelse return;
            try setIface(ui, ifaces, .{ .name = name, .kind = .static, .address = addr, .gateway = if (gw.len > 0) gw else null });
        },
    }
}

/// The WiFi network. Esc changes nothing.
fn wifiScreen(ui: *Ui, p: *Probe, net: *answers_mod.Network) !void {
    var items: std.ArrayList(Item) = .empty;
    try items.append(ui.arena, .{ .label = "No WiFi", .detail = "remove the WiFi setting" });
    try items.append(ui.arena, .{ .label = "Add a hidden network", .detail = "type the name of a network that does not broadcast it" });
    const found = try scanWifi(ui, p.*);
    for (found) |n| try items.append(ui.arena, .{ .label = n });
    const pick = try menu(ui, "WiFi", "Connect to a wireless network. Networks in range are listed when the live system can scan.", items.items, if (net.wifi == null) 0 else 1) orelse return;
    if (pick == 0) {
        net.wifi = null;
        return;
    }
    var hidden = false;
    const ssid = if (pick == 1) blk: {
        hidden = true;
        break :blk try input(ui, "Hidden network", "The network name (SSID), exactly as it is set on the router.", if (net.wifi) |w| w.ssid else "", .{ .validate = ssidError }) orelse return;
    } else found[pick - 2];
    const psk = try input(ui, ui.fmt("Passphrase for {s}", .{ssid}), "The WPA passphrase (8-63 characters). It is never shown or logged.", "", .{ .secret = true, .validate = pskError }) orelse return;
    const wf: answers_mod.Wifi = .{ .ssid = ssid, .psk = psk, .hidden = hidden };
    if (try yesNo(ui, "Test the connection", "Try to connect now, on the live system?", "test it", "skip the test", false) orelse false) {
        _ = try message(ui, "WiFi test", &.{testWifi(ui, wf)}, normal, "Enter: continue");
    }
    net.wifi = wf;
}

fn netService(name: []const u8) bool {
    for (probe_mod.net_service_names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The services that will be on: a manual network switches the network services off.
fn shownStates(ui: *Ui, p: Probe, d: *const Draft) ![]bool {
    const manual = if (d.network) |n| n.mode == .manual else false;
    const on = try ui.arena.dupe(bool, d.svc_on);
    for (p.services, on) |sv, *o| if (manual and netService(sv.name)) {
        o.* = false;
    };
    return on;
}

/// The `selinux` service, when the image has both it and an SELinux config: its tick and the SELinux mode are one
/// setting (off = disabled).
fn selinuxService(p: Probe) ?usize {
    if (!p.selinux) return null;
    for (p.services, 0..) |sv, i| if (std.mem.eql(u8, sv.name, "selinux")) return i;
    return null;
}

fn serviceItems(ui: *Ui, p: Probe, d: *Draft) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    const mode: ?answers_mod.NetMode = if (d.network) |n| n.mode else null;
    const on = try shownStates(ui, p, d);
    const conflicts = try probe_mod.serviceConflicts(ui.arena, p.services, on);
    for (p.services, 0..) |sv, i| {
        const net_svc = netService(sv.name);
        const note: []const u8 = if (net_svc and mode == .@"manual-shell") "   (set by hand)" else if (net_svc and mode == .manual) "   (off: manual network)" else if (sv.network) "   (network server)" else if (sv.missing_dep != null) "   (missing dependency)" else if (sv.core) "   (needed)" else if (sv.recommended) "   (recommended)" else if (selinuxService(p) == i) "   (off = SELinux disabled)" else "";
        const zfs_needed = d.root_fs == .zfs and std.mem.eql(u8, sv.name, "zfs");
        const clash: []const u8 = for (conflicts) |c| {
            if (std.mem.eql(u8, c.a, sv.name)) break ui.fmt("   (conflicts with {s})", .{c.b});
            if (std.mem.eql(u8, c.b, sv.name)) break ui.fmt("   (conflicts with {s})", .{c.a});
        } else "";
        try items.append(ui.arena, .{
            .label = ui.fmt("[{c}] {s}{s}{s}", .{ @as(u8, if (on[i]) 'x' else ' '), sv.name, if (zfs_needed) "   (needed: ZFS root)" else note, clash }),
            .detail = sv.label,
            .bad = clash.len > 0,
            .enabled = !zfs_needed and !sv.core and (sv.enabled or sv.missing_dep == null) and !(net_svc and (mode == .manual or mode == .@"manual-shell")),
        });
    }
    try items.append(ui.arena, .{ .label = "Done", .detail = "keep these choices" });
    return items.items;
}

/// Ticks the dinit services that start at boot. Starts as the image has them.
fn screenServices(ui: *Ui, p: Probe, d: *Draft) !bool {
    if (d.svc_on.len != p.services.len) {
        d.svc_on = try ui.arena.alloc(bool, p.services.len);
        // Interface names stay the same from one boot to the next only if udev-persist-net runs, so it starts ticked.
        for (p.services, 0..) |sv, i| d.svc_on[i] = sv.preset orelse (sv.enabled or (std.mem.eql(u8, sv.name, "udev-persist-net") and !sv.core and sv.missing_dep == null));
        if (selinuxService(p)) |i| d.svc_on[i] = d.selinux != .disabled;
    }
    // A ZFS root needs its service, whatever was chosen before the filesystem was.
    if (d.root_fs == .zfs) for (p.services, 0..) |sv, i| if (std.mem.eql(u8, sv.name, "zfs")) {
        d.svc_on[i] = true;
    };
    var cur: usize = 0;
    var top: usize = 0;
    while (true) {
        const items = try serviceItems(ui, p, d);
        const pick = try tickMenu(ui, "Services", "Services started at boot. Space ticks or unticks one (Enter works too). Servers that listen on the network are marked; they stay as the image has them unless you change them. RED means services that conflict with each other are both ticked.", items, cur, &top) orelse return false;
        cur = pick;
        if (pick == p.services.len) {
            const conflicts = try probe_mod.serviceConflicts(ui.arena, p.services, try shownStates(ui, p, d));
            if (conflicts.len == 0) return true;
            var text: std.ArrayList(u8) = .empty;
            for (conflicts) |c| try text.appendSlice(ui.arena, ui.fmt("{s} and {s}: {s} ", .{ c.a, c.b, c.why }));
            if (try yesNo(ui, "Services that work against each other", text.items, "keep both, as chosen", "go back to the list", false) orelse false) return true;
            continue;
        }
        if (d.svc_on[pick]) if (probe_mod.recommendedWhy(p.services[pick].name)) |why| {
            const intro = ui.fmt("{s} {s}", .{ p.services[pick].name, why });
            if (!(try yesNo(ui, "Switch it off?", intro, "switch it off", "keep it on", false) orelse false)) continue;
        };
        d.svc_on[pick] = !d.svc_on[pick];
        if (selinuxService(p) == pick) {
            if (!d.svc_on[pick]) d.selinux = .disabled else if (d.selinux == .disabled) d.selinux = .enforcing;
        }
    }
}

fn yesNo(ui: *Ui, title: []const u8, intro: []const u8, yes: []const u8, no: []const u8, start_yes: bool) !?bool {
    const items = [_]Item{ .{ .label = "Yes", .detail = yes }, .{ .label = "No", .detail = no } };
    const pick = try menu(ui, title, intro, &items, if (start_yes) 0 else 1) orelse return null;
    return pick == 0;
}

/// Runs `ssh-keygen -l -f` on `key`. `label`: its size, fingerprint, comment and type; `bad`: why ssh-keygen
/// refuses it. When ssh-keygen can't be run the key is accepted on its syntax, labelled with its type and comment.
fn describeKey(ui: *Ui, key: []const u8) struct { label: []const u8, bad: ?[]const u8 = null } {
    const plain = keyLabel(ui.arena, key) catch key;
    const io = ui.io orelse return .{ .label = plain };
    const dir = "/run/dkrescue-install";
    Io.Dir.cwd().createDirPath(io, dir) catch return .{ .label = plain };
    const path = dir ++ "/key-check.pub";
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = ui.fmt("{s}\n", .{key}) }) catch return .{ .label = plain };
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    const r = std.process.run(ui.arena, io, .{ .argv = &.{ "ssh-keygen", "-l", "-f", path } }) catch return .{ .label = plain };
    if (r.term.success()) return .{ .label = std.mem.trim(u8, r.stdout, " \n") };
    return .{ .label = plain, .bad = ui.fmt("ssh-keygen: {s}", .{std.mem.trim(u8, if (r.stderr.len > 0) r.stderr else r.stdout, " \n")}) };
}

/// A key line shown without its base64: the type and the comment.
pub fn keyLabel(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    var it = std.mem.tokenizeAny(u8, key, " \t");
    const kind = it.next() orelse return "";
    _ = it.next() orelse return kind;
    const comment = std.mem.trim(u8, it.rest(), " \t");
    return if (comment.len == 0) kind else std.fmt.allocPrint(arena, "{s} {s}", .{ kind, comment });
}

/// "512 MiB", "1 GiB": the automatic layout's ESP.
fn espSize(mib: u64) []const u8 {
    return if (mib == 1024) "1 GiB" else if (mib == 512) "512 MiB" else "?";
}

/// What the summary says about the keys.
fn keysSummary(ui: *Ui, sh: answers_mod.Ssh) []const u8 {
    const given: []const u8 = switch (sh.authorized_keys.len) {
        0 => "",
        1 => "1 given",
        else => ui.fmt("{d} given", .{sh.authorized_keys.len}),
    };
    const gen: []const u8 = if (!sh.generate_key) "" else if (sh.key_backup) |b| ui.fmt("generated (backed up to {s})", .{b}) else "generated";
    if (given.len == 0 and gen.len == 0) return "none";
    if (given.len == 0) return gen;
    if (gen.len == 0) return given;
    return ui.fmt("{s}, {s}", .{ given, gen });
}

fn keyError(s: []const u8) ?[]const u8 {
    if (s.len == 0) return null;
    return if (answers_mod.validPubKey(std.mem.trim(u8, s, " \t"))) null else "Not an OpenSSH public key line (ssh-ed25519 AAAA... comment).";
}

/// One key offered on the key screen.
const KeyChoice = struct {
    line: []const u8,
    /// The file it was read from; "" when pasted or chosen before.
    from: []const u8,
    label: []const u8,
    /// Why ssh-keygen refuses it: such a key can't be ticked.
    bad: ?[]const u8 = null,
    on: bool = false,
};

/// Adds a key to the list, or ticks the same key when it is there already (duplicates are one row).
fn addChoice(ui: *Ui, list: *std.ArrayList(KeyChoice), line: []const u8, from: []const u8, on: bool) !void {
    for (list.items) |*c| if (answers_mod.sameKey(c.line, line)) {
        if (on and c.bad == null) c.on = true;
        return;
    };
    const k = describeKey(ui, line);
    try list.append(ui.arena, .{ .line = std.mem.trim(u8, line, " \t"), .from = from, .label = k.label, .bad = k.bad, .on = on and k.bad == null });
}

/// Adds every key line of the file at `path`. Returns why nothing was added, or null.
fn addKeyFile(ui: *Ui, list: *std.ArrayList(KeyChoice), path: []const u8, on: bool) !?[]const u8 {
    const io = ui.io orelse return "can't read files here";
    const text = Io.Dir.cwd().readFileAlloc(io, path, ui.arena, .limited(64 * 1024)) catch return ui.fmt("Can't read {s}.", .{path});
    const lines = try answers_mod.pubKeyLines(ui.arena, text);
    if (lines.len == 0) return ui.fmt("{s} has no OpenSSH public key line.", .{path});
    for (lines) |l| try addChoice(ui, list, l, path, on);
    return null;
}

/// Media the key screens mounted: let go of when the screens are left, except the one the generated key is to be
/// backed up to (its folder is under the mount point).
const KeyMedia = struct {
    mounted: std.ArrayList([]const u8) = .empty,
    /// The devices that were mounted to look for keys and had some, for the screen's text.
    found_on: std.ArrayList([]const u8) = .empty,

    fn release(self: *KeyMedia, ui: *Ui, keep: ?[]const u8) void {
        const io = ui.io orelse return;
        for (self.mounted.items) |mp| {
            if (keep) |k| if (std.mem.startsWith(u8, k, mp) and (k.len == mp.len or k[mp.len] == '/')) continue;
            _ = std.process.run(ui.arena, io, .{ .argv = &.{ "umount", mp } }) catch {};
            Io.Dir.cwd().deleteDir(io, mp) catch {};
        }
        self.mounted.clearRetainingCapacity();
    }

    fn add(self: *KeyMedia, ui: *Ui, mp: []const u8) !void {
        for (self.mounted.items) |m| if (std.mem.eql(u8, m, mp)) return;
        try self.mounted.append(ui.arena, mp);
    }
};

/// Where the key screens mount `dev`: /run/dkinstall-keys/<device name>.
fn keyMountPoint(ui: *Ui, dev: []const u8) []const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, dev, '/')) |i| dev[i + 1 ..] else dev;
    return ui.fmt("{s}/{s}", .{ probe_mod.key_auto_root, name });
}

/// Mounts every unmounted USB stick, SD card and disc (never the target disk or the live medium) read-only and
/// keeps those with key files at the top or in keys/; the others are let go of at once.
fn mountKeyMedia(ui: *Ui, p: Probe, d: *const Draft, media: *KeyMedia) !void {
    const io = ui.io orelse return;
    const cands = try probe_mod.repoCandidates(ui.arena, p, if (d.disk) |dk| dk.name else "");
    for (cands) |c| {
        if (!probe_mod.removableTransport(c.transport, c.kind)) continue;
        const mp = keyMountPoint(ui, c.path);
        Io.Dir.cwd().createDirPath(io, mp) catch continue;
        const argv = try probe_mod.mediumMountArgv(ui.arena, c.fstype, auto_mod.mountOptions(c.fstype), c.path, mp);
        const r = std.process.run(ui.arena, io, .{ .argv = argv }) catch continue;
        if (!r.term.success()) {
            Io.Dir.cwd().deleteDir(io, mp) catch {};
            continue;
        }
        if (try probe_mod.hasKeyFiles(ui.arena, io, mp)) {
            try media.add(ui, mp);
            try media.found_on.append(ui.arena, c.path);
        } else {
            _ = std.process.run(ui.arena, io, .{ .argv = &.{ "umount", mp } }) catch {};
            Io.Dir.cwd().deleteDir(io, mp) catch {};
        }
    }
}

/// Offers the unmounted devices (never the target disk) and mounts the chosen one read-only at `mp`. Returns the
/// mount point, or null (Esc, or it did not mount: the user was told).
fn mountChosen(ui: *Ui, p: Probe, d: *const Draft, media: *KeyMedia, fixed_mp: ?[]const u8) !?[]const u8 {
    const io = ui.io orelse return null;
    const cands = try probe_mod.repoCandidates(ui.arena, p, if (d.disk) |dk| dk.name else "");
    if (cands.len == 0) {
        _ = try message(ui, "Mount", &.{"No unmounted disc or USB stick was found. (One that is mounted already is looked at where it is mounted.)"}, warn, "Enter: back");
        return null;
    }
    var ci: std.ArrayList(Item) = .empty;
    for (cands) |c| try ci.append(ui.arena, .{ .label = c.path, .detail = ui.fmt("{s}  {s}  {s}", .{ c.fstype, c.label orelse "", fmtSize(ui.arena, c.size) }) });
    const cp = try menu(ui, "Mount", "Choose the device to mount read-only. The target disk is not offered.", ci.items, 0) orelse return null;
    const mp = fixed_mp orelse keyMountPoint(ui, cands[cp].path);
    // One medium at the fixed mount point at a time.
    if (fixed_mp != null) _ = std.process.run(ui.arena, io, .{ .argv = &.{ "umount", mp } }) catch {};
    if (mountDevice(ui, cands[cp].path, cands[cp].fstype, mp)) |why| {
        _ = try message(ui, "Mount", &.{why}, warn, "Enter: back");
        return null;
    }
    try media.add(ui, mp);
    return mp;
}

const keys_hint = "Up/Down: move   Space: tick   Enter: choose   f: browse   Esc: back";

/// The keys for the new user: every key found on the media, one row per key line, to tick; keys pasted, typed
/// or browsed to are added ticked. Also whether to generate a pair, and where to back it up. False: Esc.
fn screenKeys(ui: *Ui, p: *Probe, d: *Draft, s: *answers_mod.Ssh) !bool {
    var media: KeyMedia = .{};
    var backup = s.key_backup;
    defer media.release(ui, backup);
    // A stick mounted for an earlier backup choice is let go of unless it is chosen again.
    if (backup) |b| if (std.mem.startsWith(u8, b, probe_mod.key_auto_root ++ "/")) {
        const rest = b[probe_mod.key_auto_root.len + 1 ..];
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
        try media.add(ui, ui.fmt("{s}/{s}", .{ probe_mod.key_auto_root, name }));
    };
    try mountKeyMedia(ui, p.*, d, &media);
    var list: std.ArrayList(KeyChoice) = .empty;
    for (s.authorized_keys) |k| try addChoice(ui, &list, k, "", true);
    if (ui.io) |io| for (try probe_mod.findPubFiles(ui.arena, io, &probe_mod.key_roots)) |f| {
        _ = try addKeyFile(ui, &list, f, false);
    };
    var gen = s.generate_key;
    var cur: usize = 0;
    var top: usize = 0;
    while (true) {
        const n = list.items.len;
        var items: std.ArrayList(Item) = .empty;
        for (list.items) |c| try items.append(ui.arena, .{
            .label = ui.fmt("[{c}] {s}", .{ @as(u8, if (c.on) 'x' else ' '), c.label }),
            .sub = c.bad orelse if (c.from.len > 0) ui.fmt("from {s}", .{c.from}) else "chosen before",
            .bad = c.bad != null,
            .enabled = c.bad == null,
        });
        try items.append(ui.arena, .{
            .label = ui.fmt("[{c}] Generate a key pair", .{@as(u8, if (gen) 'x' else ' ')}),
            .detail = if (!gen) "ed25519, for the new user; the fingerprint is shown at the end" else if (backup) |b| ui.fmt("backed up to {s}", .{b}) else "no backup: it is only on the new system",
        });
        try items.append(ui.arena, .{ .label = "Paste a public key...", .detail = "one line: ssh-ed25519 AAAA... comment" });
        try items.append(ui.arena, .{ .label = "Type a path...", .detail = "a key file, or a folder to browse" });
        try items.append(ui.arena, .{ .label = "Browse for a key file...", .detail = "f" });
        try items.append(ui.arena, .{ .label = "Mount a disc or USB stick...", .detail = "read-only at " ++ key_mount_point });
        try items.append(ui.arena, .{ .label = "Done", .detail = "authorize the ticked keys" });
        const looked: []const u8 = if (media.found_on.items.len > 0) ui.fmt(" Mounted read-only to look: {s}.", .{try std.mem.join(ui.arena, ", ", media.found_on.items)}) else "";
        const intro = ui.fmt("Public keys let the user log in over ssh without a password. Space ticks a key (Enter works too); choose Done when finished. Keys are *.pub files at the top of a medium or in its keys/ folder, on media under /run/live/host, /media, /run/media and /mnt, and on USB sticks, SD cards and discs.{s} {d} found.", .{ looked, n });
        const act = try menuEx(ui, "Keys for the new user", intro, items.items, cur, .{ .space_picks = true, .keep_top = &top, .cur_out = &cur, .hint = keys_hint, .keys = &.{'f'} }) orelse return false;
        const pick: usize = switch (act) {
            .pick, .tick => |i| i,
            .key => n + 3,
        };
        if (pick < n) {
            list.items[pick].on = !list.items[pick].on;
            continue;
        }
        switch (pick - n) {
            0 => if (gen) {
                gen = false;
                backup = null;
            } else if (try chooseBackup(ui, p.*, d, &media)) |b| {
                gen = true;
                backup = b;
            },
            1 => {
                const typed = try input(ui, "Public key", "Paste the public key (one line). It is added to the list, ticked; paste again for another.", "", .{ .validate = keyError }) orelse continue;
                const k = std.mem.trim(u8, typed, " \t");
                if (k.len == 0) continue;
                const before = list.items.len;
                try addChoice(ui, &list, k, "", true);
                if (list.items.len > before) if (list.items[before].bad) |why| {
                    _ = try message(ui, "Public key", &.{why}, warn, "Enter: back");
                    _ = list.pop();
                };
            },
            2 => {
                const path = try input(ui, "Key file", "Path of a public key file, or of a folder to browse.", "", .{ .validate = nonEmpty }) orelse continue;
                const io = ui.io orelse continue;
                const st = Io.Dir.cwd().statFile(io, path, .{}) catch {
                    _ = try message(ui, "Key file", &.{ui.fmt("There is no {s}.", .{path})}, warn, "Enter: back");
                    continue;
                };
                const file = if (st.kind == .directory) (try browse(ui, "Choose a key file", path, false) orelse continue) else path;
                if (try addKeyFile(ui, &list, file, true)) |why| _ = try message(ui, "Key file", &.{why}, warn, "Enter: back");
            },
            3 => {
                const io = ui.io orelse continue;
                const file = try browse(ui, "Choose a key file", browseStart(io), false) orelse continue;
                if (try addKeyFile(ui, &list, file, true)) |why| _ = try message(ui, "Key file", &.{why}, warn, "Enter: back");
            },
            4 => if (try mountChosen(ui, p.*, d, &media, key_mount_point)) |mp| {
                for (try probe_mod.findPubFiles(ui.arena, ui.io.?, &.{mp})) |f| _ = try addKeyFile(ui, &list, f, false);
            },
            else => {
                var keys: std.ArrayList([]const u8) = .empty;
                for (list.items) |c| if (c.on) {
                    _ = try answers_mod.addKey(ui.arena, &keys, c.line);
                };
                s.authorized_keys = keys.items;
                s.generate_key = gen;
                s.key_backup = if (gen) backup else null;
                return true;
            },
        }
    }
}

/// Where to back the generated key pair up: a folder on a mounted medium, a device to mount, a folder browsed
/// to, or no backup. The copy is made during the install (the medium is made writable for it). Null: Esc;
/// "" never; the inner null: no backup.
fn chooseBackup(ui: *Ui, p: Probe, d: *const Draft, media: *KeyMedia) !?(?[]const u8) {
    while (true) {
        var dirs: std.ArrayList([]const u8) = .empty;
        if (ui.io) |io| try mediaFolders(ui, io, &dirs);
        var items: std.ArrayList(Item) = .empty;
        try items.append(ui.arena, .{ .label = "No backup", .detail = "the pair is only on the new system, in ~/.ssh" });
        for (dirs.items) |dir| try items.append(ui.arena, .{ .label = dir });
        try items.append(ui.arena, .{ .label = "Browse for a folder...", .detail = "f" });
        try items.append(ui.arena, .{ .label = "Mount a disc or USB stick...", .detail = "then choose a folder on it" });
        const act = try menuEx(ui, "Back up the generated key", "The generated key pair (private and public) can be copied to a USB stick as well, during the install, as <user>@<hostname>-id_ed25519 and .pub (nothing there is written over). A stick mounted read-only is made writable for the copy. If the copy fails, the install goes on and the end screen says so.", items.items, 0, .{ .hint = "Up/Down: move   Enter: choose   f: browse   Esc: back", .keys = &.{'f'} }) orelse return null;
        const pick: usize = switch (act) {
            .pick, .tick => |i| i,
            .key => dirs.items.len + 1,
        };
        if (pick == 0) return @as(?[]const u8, null);
        if (pick <= dirs.items.len) return dirs.items[pick - 1];
        const io = ui.io orelse continue;
        if (pick == dirs.items.len + 1) {
            if (try browse(ui, "Folder for the key backup", browseStart(io), true)) |dir| return dir;
            continue;
        }
        const mp = try mountChosen(ui, p, d, media, null) orelse continue;
        if (try browse(ui, "Folder for the key backup", mp, true)) |dir| return dir;
    }
}

/// The mounted media a backup can go to: each directory in /run/live/host, /media, /run/media/<user>, the key
/// screens' own mounts and /mnt/usb; its keys/ folder when it has one.
fn mediaFolders(ui: *Ui, io: Io, out: *std.ArrayList([]const u8)) !void {
    for ([_][]const u8{ "/run/live/host", "/media", probe_mod.key_auto_root, key_mount_point, "/mnt/usb" }) |root| {
        var d = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer d.close(io);
        // The manual mount point and /mnt/usb are a medium themselves.
        const single = std.mem.eql(u8, root, key_mount_point) or std.mem.eql(u8, root, "/mnt/usb");
        if (single) {
            if (isMountedDir(ui, io, root)) try out.append(ui.arena, try keysOr(ui, io, root));
            continue;
        }
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory) continue;
            try out.append(ui.arena, try keysOr(ui, io, try joinPath(ui.arena, root, e.name)));
        }
    }
}

/// `dir`/keys when there is such a folder, else `dir`.
fn keysOr(ui: *Ui, io: Io, dir: []const u8) ![]const u8 {
    const k = try joinPath(ui.arena, dir, "keys");
    const st = Io.Dir.cwd().statFile(io, k, .{}) catch return dir;
    return if (st.kind == .directory) k else dir;
}

/// Something is mounted at `dir` (it has entries: an empty mount point has none).
fn isMountedDir(ui: *Ui, io: Io, dir: []const u8) bool {
    _ = ui;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    return (it.next(io) catch null) != null;
}

/// The SSH screens, shown only when sshd is ticked in the services list (ticking it is the choice to have it):
/// root login, password login, the user's keys. The sshd settings shown start at the defaults, or what was chosen
/// before. Esc goes back a step; Esc on the first goes back to the services list.
fn screenSsh(ui: *Ui, p: *Probe, d: *Draft) !bool {
    var s: answers_mod.Ssh = d.ssh orelse .{};
    s.enable = true;
    var step: usize = 2;
    while (true) {
        switch (step) {
            2 => {
                const items = [_]Item{
                    .{ .label = "no", .detail = "root can't log in over ssh (default)" },
                    .{ .label = "prohibit-password", .detail = "root with a key only" },
                    .{ .label = "yes", .detail = "root with a password too (not recommended)" },
                };
                const pick = try menu(ui, "Root login over ssh", "sshd starts at boot (ticked in the services list). Its settings go in a drop-in file, /etc/ssh/sshd_config.d/10-dkinstall.conf; sshd_config itself is not rewritten. May root log in over ssh?", &items, @backingInt(s.root_login)) orelse return false;
                s.root_login = @fromBackingInt(@intCast(pick));
                step = 3;
            },
            3 => {
                const pw = try yesNo(ui, "Password login over ssh", "Allow logging in over ssh with a password?", "passwords and keys both work", "keys only (set up a key next)", s.password_auth) orelse {
                    step = 2;
                    continue;
                };
                s.password_auth = pw;
                step = 4;
            },
            4 => {
                if (!try screenKeys(ui, p, d, &s)) {
                    step = 3;
                    continue;
                }
                step = 5;
            },
            else => {
                const backed_up = s.generate_key and s.key_backup != null;
                if (!s.password_auth and s.authorized_keys.len == 0 and !backed_up) {
                    const why: []const u8 = if (s.generate_key)
                        "Passwords are off, and the generated private key exists only on the new system: nobody can log in over ssh until you copy ~/.ssh/id_ed25519 off it at the console. It has no passphrase. Go on?"
                    else
                        "Passwords are off and no key is set up: nobody could log in over ssh. Go on anyway?";
                    const ok = try yesNo(ui, "No way to log in over ssh yet", why, if (s.generate_key) "go on, I will copy the key at the console" else "go on, I will add a key later", "go back and choose a key or allow passwords", false) orelse {
                        step = 4;
                        continue;
                    };
                    if (!ok) {
                        step = 4;
                        continue;
                    }
                    s.allow_lockout = true;
                } else s.allow_lockout = false;
                d.ssh = s;
                return true;
            },
        }
    }
}

/// SELinux mode, starting at enforcing. NTP and the firewall are
/// chosen in the services list.
fn screenOther(ui: *Ui, p: Probe, d: *Draft) !bool {
    const items = [_]Item{
        .{ .label = "As the image has it", .detail = "leave /etc/selinux/config as the image ships it" },
        .{ .label = "permissive", .detail = "log denials only" },
        .{ .label = "enforcing", .detail = "enforce the policy (the default)" },
        .{ .label = "disabled", .detail = "no SELinux" },
    };
    const pick = try menu(ui, "SELinux mode", "Written to /etc/selinux/config in the new system.", &items, if (d.selinux) |m| @as(usize, @backingInt(m)) + 1 else 0) orelse return false;
    d.selinux = if (pick == 0) null else @fromBackingInt(@intCast(pick - 1));
    if (selinuxService(p)) |i| if (d.svc_on.len == p.services.len) {
        d.svc_on[i] = d.selinux != .disabled;
    };
    return true;
}

fn ssh_on_summary(a: answers_mod.Answers, p: Probe) bool {
    if (a.ssh) |sh| if (sh.enable) |e| return e;
    for (a.services_enable) |n| if (std.mem.eql(u8, n, "sshd")) return true;
    for (a.services_disable) |n| if (std.mem.eql(u8, n, "sshd")) return false;
    if (probe_mod.findService(p.services, "sshd")) |sv| return sv.wanted();
    return false;
}

fn buildAnswers(ui: *Ui, d: *const Draft, p: Probe) !answers_mod.Answers {
    var en: std.ArrayList([]const u8) = .empty;
    var dis: std.ArrayList([]const u8) = .empty;
    const nm: ?answers_mod.NetMode = if (d.network) |n| n.mode else null;
    if (d.svc_on.len == p.services.len) for (p.services, 0..) |sv, i| {
        if (netService(sv.name) and (nm == .manual or nm == .@"manual-shell")) continue;
        if (d.svc_on[i] and !sv.enabled) try en.append(ui.arena, sv.name);
        if (!d.svc_on[i] and (sv.enabled or sv.wanted())) try dis.append(ui.arena, sv.name);
    };
    const chosen = d.partitioning == .existing;
    return .{
        .domain = d.domain,
        .network = d.network,
        .services_enable = en.items,
        .services_disable = dis.items,
        .ssh = d.ssh,
        .selinux = d.selinux,
        .encrypt_passphrase = if (mayEncrypt(p, d)) d.passphrase else null,
        .text_login_entry = mayAddTextEntry(p, d) and d.text_login_entry,
        .disk = d.disk.?.name,
        .partitioning = d.partitioning,
        .root_fs = d.root_fs,
        .bootloader = d.bootloader,
        .root = if (!chosen) null else if (d.root) |r| r.name else null,
        .esp = if (!chosen) null else if (d.esp) |e| e.name else null,
        .bios_boot = if (!chosen) null else if (d.bios_boot) |b| b.name else null,
        .format_root = !chosen or d.format_root,
        .format_esp = chosen and d.format_esp,
        .set_esp_type = chosen and d.set_esp_type,
        .set_bios_boot_type = chosen and d.set_bios_boot_type,
        .firmware = if (d.force_bios) .bios else .auto,
        .shrink = if (d.partitioning == .@"free-space") d.shrink else null,
        .shrink_gib = if (d.partitioning == .@"free-space" and d.shrink != null) d.shrink_gib else 0,
        .root_options = if (d.partitioning == .existing) d.root_options else null,
        .mounts = d.mounts,
        .system_snapshots = d.system_snapshots,
        .hostname = d.hostname,
        .root_pw = .{ .plain = d.root_pw },
        .user = d.user,
        .user_pw = .{ .plain = d.user_pw },
        .user_admin = d.user_admin,
        .extra_users = d.extra_users,
        .timezone = d.timezone,
        .keymap = d.keymap,
        .packages = d.packages,
        .keep_repo = d.keep_repo,
        .trust_medium_key = d.trust_medium_key,
        .upgrade = d.upgrade,
        .online = d.online,
    };
}

/// The probe with the firmware that is installed for.
fn planFirmware(p: Probe, d: *const Draft) Probe {
    var q = p;
    if (d.force_bios) q.firmware = .bios;
    return q;
}

/// Builds the summary, asks for the typed confirmation. Null means back.
fn screenSummary(ui: *Ui, p: Probe, env: Env, d: *const Draft) !?Done {
    var a = try buildAnswers(ui, d, p);
    const disk = d.disk.?;
    // Lets the plan be made and shown; it is only returned after confirmWindows.
    a.erase_windows = (try windows.atRisk(ui.arena, p, a)).len > 0;
    a.replace_windows_boot_code = (try windows.bootCodeAtRisk(ui.arena, p, a)).len > 0;
    const result = try plan_mod.build(ui.arena, p, a, env.ids);
    var plan = switch (result) {
        .plan => |pl| pl,
        .refused => |why| {
            _ = try message(ui, "This can't be installed", &.{why}, danger, "Enter or Esc: back");
            return null;
        },
    };

    var lines: std.ArrayList(Line) = .empty;
    try lines.append(ui.arena, .{ .text = ui.fmt("Disk: /dev/{s}  {s}  {s}", .{ disk.name, fmtSize(ui.arena, disk.size), disk.model orelse "" }), .attr = bold });
    if (d.partitioning == .auto) {
        const esp = espSize(plan_mod.autoEsp(p, a, disk));
        try lines.append(ui.arena, .{ .text = "The whole disk will be ERASED:", .attr = danger });
        if (describeContents(ui.arena, disk)) |c| {
            try lines.append(ui.arena, .{ .text = ui.fmt("  found: {s}", .{c}), .attr = danger });
        } else try lines.append(ui.arena, .{ .text = "  (nothing found on it)", .attr = dim });
        if (a.encrypt_passphrase != null) {
            try lines.append(ui.arena, .{ .text = ui.fmt("Layout: 1 MiB BIOS boot, {s} ESP, 2 GiB /boot, rest encrypted root ({s})", .{ esp, fs_mod.info(d.root_fs).name }) });
            try lines.append(ui.arena, .{ .text = "The root is ENCRYPTED. Lose the passphrase and the data is gone.", .attr = warn });
        } else if (d.root_fs == .zfs) {
            try lines.append(ui.arena, .{ .text = ui.fmt("Layout: 1 MiB BIOS boot, {s} ESP, 2 GiB /boot, rest ZFS pool rpool (/home its own dataset)", .{esp}) });
        } else if (plan_mod.makesBoot(a.partitioning, a.bootloader, a.root_fs) or plan_mod.snapshotLayout(p, a.partitioning, a.bootloader, a.root_fs)) {
            try lines.append(ui.arena, .{ .text = ui.fmt("Layout: 1 MiB BIOS boot, {s} ESP, 2 GiB /boot, rest root ({s})", .{ esp, fs_mod.info(d.root_fs).name }) });
        } else try lines.append(ui.arena, .{ .text = ui.fmt("Layout: 1 MiB BIOS boot, {s} ESP (FAT32), rest root ({s})", .{ esp, fs_mod.info(d.root_fs).name }) });
    } else if (d.partitioning == .@"free-space") {
        var after = disk;
        if (a.shrink) |name| {
            const w = (try shrink_mod.shrink(ui.arena, planFirmware(p, d), disk, name, a.shrink_gib)).ok;
            after = w.disk;
            for ([_][]const u8{
                ui.fmt("Windows partition {s} will be SHRUNK from {s} to {s}.", .{ w.part.path, fmtSize(ui.arena, w.part.size), fmtSize(ui.arena, w.bytes) }),
                "BACK UP your files first. Do not turn the computer off while it runs.",
                "Windows checks the drive the next time it starts, and may restart: let it.",
            }) |t| try lines.append(ui.arena, .{ .text = t, .attr = danger });
        }
        const s = (try plan_mod.freeSpace(ui.arena, planFirmware(p, d), after, null)).ok;
        for ([_][]const u8{
            if (plan_mod.makesBoot(a.partitioning, a.bootloader, a.root_fs))
                ui.fmt("NEW /boot (2 GiB) and root ({s}) partitions take {s} of unused space.", .{ fs_mod.info(d.root_fs).name, fmtSize(ui.arena, s.free.bytes()) })
            else
                ui.fmt("A NEW root partition ({s}) takes {s} of unused space.", .{ fs_mod.info(d.root_fs).name, fmtSize(ui.arena, s.free.bytes()) }),
            ui.fmt("ESP {s} is shared: boot files are added to it, it is not formatted.", .{s.esp.path}),
            "No other partition is formatted, resized or deleted.",
        }) |t| try lines.append(ui.arena, .{ .text = t, .attr = bold });
        try lines.append(ui.arena, .{ .text = "The partition table is changed. Back up anything you can't lose first.", .attr = warn });
    } else {
        if (d.format_root) {
            try lines.append(ui.arena, .{ .text = ui.fmt("Root {s} will be FORMATTED ({s}); everything on it is lost.", .{ d.root.?.path, fs_mod.info(d.root_fs).name }), .attr = danger });
        } else {
            for ([_][]const u8{
                ui.fmt("Root {s} is NOT BEING FORMATTED. Its filesystem and files stay, and the system is copied over them:", .{d.root.?.path}),
                "  files with the same names are replaced, including settings in /etc.",
                "  Leftover programs and libraries can break the new system.",
                "  Old home folders may not belong to the new user's number.",
                "  Free space is not checked; the copy fails if it runs out.",
            }) |t| try lines.append(ui.arena, .{ .text = t, .attr = danger });
            if (d.bootloader == .grub and d.root_fs == .xfs) try lines.append(ui.arena, .{ .text = "  GRUB can't read some XFS features, and this is not checked.", .attr = danger });
        }
        if (d.esp) |e| {
            try lines.append(ui.arena, if (d.format_esp)
                .{ .text = ui.fmt("ESP {s} will be FORMATTED (FAT32).", .{e.path}), .attr = danger }
            else
                .{ .text = ui.fmt("ESP {s} is NOT BEING FORMATTED; it is kept as it is.", .{e.path}) });
        }
        if (d.set_esp_type) try lines.append(ui.arena, .{ .text = "The ESP's partition type will be changed.", .attr = warn });
        if (d.set_bios_boot_type) try lines.append(ui.arena, .{ .text = ui.fmt("{s} will become the BIOS boot partition; its contents are OVERWRITTEN.", .{d.bios_boot.?.path}), .attr = danger });
        if (a.root_options) |o| try lines.append(ui.arena, .{ .text = ui.fmt("Mount options for /: {s}", .{o}) });
    }
    for (a.mounts) |m| try lines.append(ui.arena, if (mounts_mod.isSwap(m.at)) (if (m.format)
        Line{ .text = ui.fmt("{s} will be FORMATTED as swap space.", .{m.device}), .attr = danger }
    else
        Line{ .text = ui.fmt("{s} is NOT BEING FORMATTED; its swap space is used as it is.", .{m.device}) }) else if (m.format)
        .{ .text = ui.fmt("{s} will be FORMATTED ({s}) and mounted at {s}.", .{ m.device, fs_mod.info(m.fs).name, m.at }), .attr = danger }
    else
        .{ .text = ui.fmt("{s} is NOT BEING FORMATTED; it is kept as it is and mounted at {s}.", .{ m.device, m.at }) });
    if (plan_mod.snapshotLayout(p, a.partitioning, a.bootloader, a.root_fs))
        try lines.append(ui.arena, .{ .text = ui.fmt("Layout for snapshots: /home, /var/log and /var/cache are kept apart; /boot is its own partition. Snapshots: {s}.", .{if (a.system_snapshots) "on" else "off"}) });
    if (a.mounts.len > 0 and a.encrypt_passphrase != null) try lines.append(ui.arena, .{ .text = "The other drives are NOT encrypted; only / is.", .attr = warn });
    try lines.append(ui.arena, .{ .text = ui.fmt("Boot loader: {s}   Root filesystem: {s}", .{ bl_mod.info(d.bootloader).name, fs_mod.info(d.root_fs).name }) });
    try lines.append(ui.arena, .{ .text = ui.fmt("Hostname: {s}   User: {s}   Timezone: {s}   Keymap: {s}", .{ d.hostname, d.user, d.timezone, d.keymap }) });
    if (d.extra_users.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (d.extra_users) |u| try names.print(ui.arena, "{s}{s}", .{ if (names.items.len > 0) ", " else "", u.name });
        try lines.append(ui.arena, .{ .text = ui.fmt("Other users: {s}", .{names.items}) });
    }
    try lines.append(ui.arena, .{ .text = "Passwords: root set, user set" });
    if (a.network) |n| {
        switch (n.mode) {
            .guided => {
                try lines.append(ui.arena, .{ .text = ui.fmt("Network: {d} interface setting(s){s}", .{ n.ifaces.len, if (n.wifi != null) ", WiFi (passphrase hidden)" else "" }) });
            },
            .copy => try lines.append(ui.arena, .{ .text = ui.fmt("Network: copy the live connection {s}", .{n.copy orelse "?"}) }),
            .manual => {
                try lines.append(ui.arena, .{ .text = "Network: NOT configured; network services off.", .attr = warn });
                try lines.append(ui.arena, .{ .text = "  The installed system has no network until you configure it.", .attr = warn });
                if (p.services.len > 0) if (ssh_on_summary(a, p)) try lines.append(ui.arena, .{ .text = "  sshd is enabled but will have nothing to listen on.", .attr = warn });
            },
            .@"manual-shell" => {
                try lines.append(ui.arena, .{ .text = "Network: configured by hand in a shell during the install.", .attr = warn });
                try lines.append(ui.arena, .{ .text = "  Without your changes the installed system has no network.", .attr = warn });
                if (ssh_on_summary(a, p)) try lines.append(ui.arena, .{ .text = "  sshd is enabled but will have nothing to listen on without a network.", .attr = warn });
            },
        }
    }
    if (p.services.len > 0) {
        const on = try ui.arena.dupe(bool, if (d.svc_on.len == p.services.len) d.svc_on else try serviceStates(ui, p));
        for (try probe_mod.serviceConflicts(ui.arena, p.services, on)) |c|
            try lines.append(ui.arena, .{ .text = ui.fmt("Services {s} and {s}: {s}", .{ c.a, c.b, c.why }), .attr = warn });
    }
    for (a.services_enable) |n| try lines.append(ui.arena, .{ .text = ui.fmt("Service enabled at boot: {s}", .{n}) });
    for (a.services_disable) |n| try lines.append(ui.arena, .{ .text = ui.fmt("Service disabled at boot: {s}", .{n}) });
    if (a.ssh) |sh| try lines.append(ui.arena, .{ .text = ui.fmt("SSH: sshd {s}, root login {s}, passwords {s}, key: {s}", .{
        if (sh.enable) |e| (if (e) "on" else "off") else "as is",
        @tagName(sh.root_login),
        if (sh.password_auth) "allowed" else "off",
        keysSummary(ui, sh),
    }), .attr = if (!sh.password_auth and sh.authorized_keys.len == 0 and !(sh.generate_key and sh.key_backup != null)) warn else normal });
    if (a.ntp) |v| try lines.append(ui.arena, .{ .text = ui.fmt("NTP: {s}", .{if (v) "on" else "off"}) });
    if (a.firewall) |v| try lines.append(ui.arena, .{ .text = ui.fmt("Firewall: {s}", .{if (v) "on" else "off"}) });
    if (a.selinux) |m| try lines.append(ui.arena, .{ .text = ui.fmt("SELinux mode: {s}", .{@tagName(m)}) });
    const pkg_from: []const u8 = if (d.online) "the online repositories" else if (p.repo) |r| r.root else "?";
    if (d.upgrade) try lines.append(ui.arena, .{ .text = ui.fmt("Upgrade the installed system from {s}", .{pkg_from}) });
    if (d.packages.len > 0) {
        try lines.append(ui.arena, .{ .text = ui.fmt("Extra packages: {d} from {s}{s}", .{ d.packages.len, pkg_from, if (d.keep_repo and !d.online) " (repository kept, commented out)" else "" }) });
    }
    try lines.append(ui.arena, if (d.force_bios)
        .{ .text = "Firmware: BIOS (your choice; the live system booted with UEFI)", .attr = warn }
    else
        .{ .text = ui.fmt("Firmware: {s}", .{if (p.firmware == .uefi) "UEFI" else "BIOS"}) });
    // The summary as shown, saved on the new system before the log is copied there.
    {
        var sw: Io.Writer.Allocating = .init(ui.arena);
        for (lines.items) |l| try sw.writer.print("{s}\n", .{l.text});
        const steps = try ui.arena.alloc(plan_mod.Step, plan.steps.len + 1);
        var n: usize = 0;
        for (plan.steps) |st| {
            if (std.mem.eql(u8, st.desc, plan_mod.copy_log_desc)) {
                steps[n] = .{ .desc = "Save the summary on the new system", .action = .{ .write_file = .{ .path = plan_mod.target_summary, .contents = sw.written(), .mode = 0o600 } }, .soft = true };
                n += 1;
            }
            steps[n] = st;
            n += 1;
        }
        plan.steps = steps[0..n];
    }
    try lines.append(ui.arena, .{ .text = "" });
    try lines.append(ui.arena, .{ .text = "Commands that will run:", .attr = bold });

    var w: Io.Writer.Allocating = .init(ui.arena);
    try plan.writeDryRun(&w.writer);
    var it = std.mem.splitScalar(u8, w.written(), '\n');
    while (it.next()) |l| {
        const attr: Attr = if (std.mem.startsWith(u8, l, "# ")) bold else normal;
        try lines.append(ui.arena, .{ .text = l, .attr = attr });
    }

    if (!try viewer(ui, "Summary", lines.items, "Up/Down, PgUp/PgDn: scroll   Enter: continue   Esc: back")) return null;
    if (!try adviseWindows(ui, plan, "Up/Down: scroll   Enter: continue   Esc: back")) return null;
    if (!try confirmWindows(ui, plan)) return null;
    if (!try confirmBootCode(ui, plan)) return null;

    const prompt = try confirmPrompt(ui, disk, plan);
    const typed = try input(ui, "Confirm", prompt, "", .{ .expect = disk.name, .mismatch = "That is not the disk's name." });
    if (typed == null) return null;
    return .{ .answers = a, .plan = plan };
}

// --------------------------------------------------------------- install

/// What the user chose when the install ended.
pub const InstallEnd = enum { reboot, live, quit };

const out_cols = 200;
const out_rows = 40;

/// What the progress screen shows while steps run.
const Progress = struct {
    ui: *Ui,
    steps: []const plan_mod.Step,
    stack: probe_mod.NetStack = .none,
    cur: usize = 0,
    text: []const u8 = "",
    /// Percentage from a progress-only output line (unsquashfs), if any.
    pct: ?u8 = null,
    lines: [out_rows][out_cols]u8 = undefined,
    lens: [out_rows]usize = @splat(0),
    count: usize = 0,

    fn onStart(ctx: ?*anyopaque, index: usize, _: plan_mod.Step, text: []const u8) void {
        const self: *Progress = @ptrCast(@alignCast(ctx.?));
        self.cur = index;
        self.text = text;
        self.pct = null;
        self.draw();
    }

    fn onLine(ctx: ?*anyopaque, line: []const u8) void {
        const self: *Progress = @ptrCast(@alignCast(ctx.?));
        if (execute.isPercent(line)) {
            self.pct = std.fmt.parseInt(u8, std.mem.trim(u8, line, " \t"), 10) catch null;
        } else {
            const slot = self.count % out_rows;
            const n = @min(line.len, out_cols);
            @memcpy(self.lines[slot][0..n], line[0..n]);
            self.lens[slot] = n;
            self.count += 1;
        }
        self.draw();
    }

    /// A soft step failed: show it with its output, and ask. Enter goes on.
    fn onSoftFail(ctx: ?*anyopaque, f: execute.Failure) bool {
        const self: *Progress = @ptrCast(@alignCast(ctx.?));
        const ui = self.ui;
        ui.discardTyped();
        while (true) {
            const r = ui.frame("A step had a problem", "Enter: continue the installation   Q: stop here");
            var y = r.y;
            _ = ui.screen.text(r.x, y, ui.fmt("Step {d}: {s}", .{ f.index + 1, f.desc }), warn, @intCast(r.w));
            y += 1;
            _ = ui.screen.text(r.x, y, ui.fmt("$ {s}", .{f.text}), dim, @intCast(r.w));
            y += 1;
            _ = ui.screen.text(r.x, y, f.reason, danger, @intCast(r.w));
            y += 2;
            for (f.tail) |l| {
                if (y >= r.y + r.h - 3) break;
                _ = ui.screen.text(r.x, y, l, normal, @intCast(r.w));
                y += 1;
            }
            _ = ui.screen.text(r.x, r.y + r.h - 2, "The base system is already installed. Going on is usually right.", normal, @intCast(r.w));
            _ = ui.screen.text(r.x, r.y + r.h - 1, ui.fmt("Log: {s}", .{execute.log_path}), dim, @intCast(r.w));
            // Ctrl-C means stop, never go on.
            const k = ui.key() catch |e| return e != error.Quit;
            switch (k) {
                .enter => return true,
                .char => |c| if (c == 'q' or c == 'Q') return false,
                else => {},
            }
        }
    }

    /// The `shell` step: pause the screens, offer the shell and the editor.
    fn onShell(ctx: ?*anyopaque) void {
        const self: *Progress = @ptrCast(@alignCast(ctx.?));
        handConfig(self.ui, self.stack);
    }

    fn draw(self: *Progress) void {
        const ui = self.ui;
        const r = ui.frame("Installing", "Please wait. Nothing here can be interrupted safely.");
        const s = &ui.screen;
        const total = self.steps.len;
        const done_frac = self.cur * 100 / @max(total, 1);
        // The window of steps: two before, the current one, two after.
        var y = r.y;
        const first = self.cur -| 2;
        const last = @min(total, self.cur + 3);
        for (self.steps[first..last], first..) |st, i| {
            const mark: []const u8 = if (i < self.cur) "[ok]" else if (i == self.cur) "[..]" else "[  ]";
            const attr: Attr = if (i < self.cur) good else if (i == self.cur) bold else dim;
            _ = s.text(r.x, y, mark, attr, 4);
            _ = s.text(r.x + 5, y, st.desc, attr, @intCast(r.w - 5));
            y += 1;
        }
        y += 1;
        // Bar: the step count, and within a step the percentage if there is one.
        const bar_w: i32 = @min(r.w - 12, 60);
        const sub: usize = if (self.pct) |pc| pc else 0;
        const frac = (done_frac * 10 + sub * 10 / @max(total, 1)) / 10;
        const filled: i32 = @intCast(@as(usize, @intCast(bar_w)) * @min(frac, 100) / 100);
        _ = s.text(r.x, y, "[", normal, 1);
        for (0..@as(usize, @intCast(bar_w))) |i| {
            s.put(r.x + 1 + @as(i32, @intCast(i)), y, if (@as(i32, @intCast(i)) < filled) '#' else '-', normal);
        }
        _ = s.text(r.x + 1 + bar_w, y, "]", normal, 1);
        _ = s.text(r.x + 3 + bar_w, y, ui.fmt("{d}/{d}", .{ self.cur + 1, total }), normal, 8);
        y += 2;
        _ = s.text(r.x, y, ui.fmt("$ {s}", .{self.text}), dim, @intCast(r.w));
        y += 1;
        // The newest output lines that fit.
        const room: usize = @intCast(@max(0, r.y + r.h - y));
        const shown = @min(@min(room, self.count), out_rows);
        var k: usize = 0;
        while (k < shown) : (k += 1) {
            const slot = (self.count - shown + k) % out_rows;
            _ = s.text(r.x, y + @as(i32, @intCast(k)), self.lines[slot][0..self.lens[slot]], normal, @intCast(r.w));
        }
        ui.present() catch {};
    }
};

const edit_candidates = [_][]const u8{
    "/etc/NetworkManager/NetworkManager.conf", "/etc/dhcpcd.conf", "/etc/wpa_supplicant/wpa_supplicant.conf",
    "/etc/resolv.conf",                        "/etc/hosts",       "/etc/hostname",
};

/// Pauses the screens and runs `argv` in the target (shell or editor).
fn inTarget(ui: *Ui, stack: probe_mod.NetStack, argv: []const []const u8, banner: bool, installed: ?plan_mod.Plan) void {
    const io = ui.io orelse return;
    const t = ui.terminal orelse return;
    t.pause();
    if (banner) {
        const text = execute.shellBanner(ui.arena, stack) catch "";
        std.debug.print("{s}", .{text});
    }
    const why = if (installed) |pl| execute.shellInInstalled(ui.gpa, io, pl, argv) else execute.chrootRun(ui.gpa, io, argv);
    if (why) |w| std.debug.print("\n{s}\nPress Enter.\n", .{w});
    if (why != null) {
        var b: [1]u8 = undefined;
        _ = std.posix.read(0, &b) catch 0;
    }
    t.unpause();
    ui.screen.invalidate();
}

/// "Configure by hand": a shell in the target, or an editor on a config file,
/// until the user chooses to go on.
fn handConfig(ui: *Ui, stack: probe_mod.NetStack) void {
    const io = ui.io orelse return;
    while (true) {
        const items = [_]Item{
            .{ .label = "Open a shell in the new system", .detail = "chroot with /proc /sys /dev /run; type exit to come back" },
            .{ .label = "Edit a config file", .detail = "with $EDITOR (vi if unset)" },
            .{ .label = "Done: continue the installation" },
        };
        // Ctrl-C (often meant for the shell just left) must not carry the install on.
        const pick = menu(ui, "Configure by hand", "The new system is mounted. Configure the network (and anything else) here; the installer carries on when you choose Done.", &items, 0) catch |e| {
            if (e == error.Quit) continue;
            return;
        } orelse return;
        switch (pick) {
            0 => inTarget(ui, stack, &.{ "/bin/bash", "-l" }, true, null),
            1 => {
                var list: std.ArrayList(Item) = .empty;
                for (edit_candidates) |f| {
                    const full = ui.fmt("{s}{s}", .{ plan_mod.target, f });
                    Io.Dir.accessAbsolute(io, full, .{}) catch continue;
                    list.append(ui.arena, .{ .label = f }) catch return;
                }
                list.append(ui.arena, .{ .label = "Type a path..." }) catch return;
                const fp = menu(ui, "Edit a file", "Choose a file in the new system.", list.items, 0) catch |e| {
                    if (e == error.Quit) continue;
                    return;
                } orelse continue;
                var path = list.items[fp].label;
                if (fp == list.items.len - 1) {
                    path = (input(ui, "Edit a file", "Path inside the new system, for example /etc/hosts.", "/etc/", .{ .validate = nonEmpty }) catch |e| {
                        if (e == error.Quit) continue;
                        return;
                    }) orelse continue;
                }
                inTarget(ui, stack, &.{ "/bin/sh", "-c", "exec ${EDITOR:-vi} \"$1\"", "sh", path }, false, null);
            },
            else => return,
        }
    }
}

/// Runs `plan` with the progress screen, then the failure (SPEC.md 5.7) or
/// completion screen. Needs the real terminal.
pub fn install(ui: *Ui, io: Io, plan: plan_mod.Plan, info: []const u8, stack: probe_mod.NetStack) !InstallEnd {
    const t = ui.terminal.?;
    const progress = try ui.gpa.create(Progress);
    defer ui.gpa.destroy(progress);
    progress.* = .{ .ui = ui, .steps = plan.steps, .stack = stack };
    var runner = try execute.Runner.init(ui.gpa, io, execute.log_path, .{
        .ctx = progress,
        .on_start = Progress.onStart,
        .on_line = Progress.onLine,
        .on_soft_fail = Progress.onSoftFail,
        .on_shell = Progress.onShell,
    });
    defer runner.deinit();
    // However this is left early (the terminal going away), unmount what was mounted.
    errdefer runner.cleanup();
    runner.header(info);

    const outcome = try runner.run(plan.steps);
    ui.discardTyped();
    switch (outcome) {
        .ok => {
            while (true) {
                const r = ui.frame("Installation complete", "R: reboot   L: live system   S: shell in the installed system");
                _ = ui.screen.text(r.x, r.y, "FenrirOS is installed.", good, @intCast(r.w));
                _ = ui.screen.text(r.x, r.y + 2, "The install log and this summary were saved on the NEW system, in /var/log (fenriros-install.log, fenriros-install-summary.txt). Nothing needs copying off the live system first; read them after the reboot.", normal, @intCast(r.w));
                _ = ui.screen.text(r.x, r.y + 3, "Remove the installation medium before the computer restarts.", normal, @intCast(r.w));
                var wy = r.y + 6;
                if (runner.notes.items.len > 0) {
                    _ = ui.screen.text(r.x, wy, "Key fingerprints:", bold, @intCast(r.w));
                    wy += 1;
                    for (runner.notes.items) |n| {
                        if (wy >= r.y + r.h - 1) break;
                        _ = ui.screen.text(r.x + 2, wy, n, normal, @intCast(r.w - 2));
                        wy += 1;
                    }
                    wy += 1;
                }
                if (runner.warnings.items.len > 0) {
                    _ = ui.screen.text(r.x, wy, "Warnings (the system is installed and should boot):", warn, @intCast(r.w));
                    wy += 1;
                    for (runner.warnings.items) |w| {
                        if (wy >= r.y + r.h - 1) break;
                        _ = ui.screen.text(r.x, wy, ui.fmt("- {s}: {s}", .{ w.desc, w.reason }), warn, @intCast(r.w));
                        wy += 1;
                        if (w.tail.len > 0 and wy < r.y + r.h - 1) {
                            _ = ui.screen.text(r.x + 2, wy, w.tail[w.tail.len - 1], dim, @intCast(r.w - 2));
                            wy += 1;
                        }
                    }
                }
                const k = ui.key() catch |e| {
                    if (e == error.Quit) continue;
                    return e;
                };
                switch (k) {
                    .char => |c| switch (c) {
                        'r', 'R' => return .reboot,
                        'l', 'L' => return .live,
                        's', 'S' => inTarget(ui, stack, &.{ "/bin/bash", "-l" }, true, plan),
                        else => {},
                    },
                    else => {},
                }
            }
        },
        .failed => |f| {
            while (true) {
                const r = ui.frame("The installation stopped", "S: open a shell   Q: quit (unmounts the target)");
                var y = r.y;
                _ = ui.screen.text(r.x, y, ui.fmt("Step {d}: {s}", .{ f.index + 1, f.desc }), danger, @intCast(r.w));
                y += 1;
                _ = ui.screen.text(r.x, y, ui.fmt("$ {s}", .{f.text}), dim, @intCast(r.w));
                y += 1;
                _ = ui.screen.text(r.x, y, f.reason, danger, @intCast(r.w));
                y += 2;
                for (f.tail) |l| {
                    if (y >= r.y + r.h - 3) break;
                    _ = ui.screen.text(r.x, y, l, normal, @intCast(r.w));
                    y += 1;
                }
                y = r.y + r.h - 2;
                _ = ui.screen.text(r.x, y, ui.fmt("Log: {s}", .{execute.log_path}), normal, @intCast(r.w));
                _ = ui.screen.text(r.x, y + 1, ui.fmt("Target mounted at {s}. Quit keeps a log copy in its /var/log.", .{plan_mod.target}), normal, @intCast(r.w));
                // Ctrl-C is the same as Q: unmount, then leave.
                const k: Key = ui.key() catch |e| if (e == error.Quit) .{ .char = 'q' } else return e;
                switch (k) {
                    .char => |c| switch (c) {
                        's', 'S' => {
                            t.pause();
                            std.debug.print("\nThe target is mounted at {s}. Type exit to return.\n", .{plan_mod.target});
                            if (std.process.spawn(io, .{ .argv = &.{"/bin/sh"} })) |child| {
                                var ch = child;
                                _ = ch.wait(io) catch {};
                            } else |_| {}
                            t.unpause();
                            ui.screen.invalidate();
                        },
                        'q', 'Q' => {
                            runner.cleanup();
                            return .quit;
                        },
                        else => {},
                    },
                    else => {},
                }
            }
        },
    }
}

/// For `--answers` without `--yes-really-erase`: the plan, then the typed
/// confirmation (SPEC.md 7). Returns false if the user backed out.
pub fn confirmPlan(ui: *Ui, disk: Disk, plan: plan_mod.Plan) !bool {
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(ui.arena, .{ .text = ui.fmt("Disk: /dev/{s}  {s}  {s}", .{ disk.name, fmtSize(ui.arena, disk.size), disk.model orelse "" }), .attr = bold });
    if (describeContents(ui.arena, disk)) |c| {
        if (plan.partitioning == .auto)
            try lines.append(ui.arena, .{ .text = ui.fmt("Found on it (will be lost): {s}", .{c}), .attr = danger })
        else
            try lines.append(ui.arena, .{ .text = ui.fmt("Found on it (lost only where a command below formats it): {s}", .{c}), .attr = warn });
    } else try lines.append(ui.arena, .{ .text = "(nothing found on it)", .attr = dim });
    try lines.append(ui.arena, .{ .text = "" });
    var w: Io.Writer.Allocating = .init(ui.arena);
    try plan.writeDryRun(&w.writer);
    var it = std.mem.splitScalar(u8, w.written(), '\n');
    while (it.next()) |l| try lines.append(ui.arena, .{ .text = l, .attr = if (std.mem.startsWith(u8, l, "# ")) bold else normal });
    if (!try viewer(ui, "Summary", lines.items, "Up/Down, PgUp/PgDn: scroll   Enter: continue   Esc: quit")) return false;
    if (!try adviseWindows(ui, plan, "Up/Down: scroll   Enter: continue   Esc: quit")) return false;
    if (!try confirmWindows(ui, plan)) return false;
    if (!try confirmBootCode(ui, plan)) return false;
    const prompt = try confirmPrompt(ui, disk, plan);
    return (try input(ui, "Confirm", prompt, "", .{ .expect = disk.name, .mismatch = "That is not the disk's name." })) != null;
}

/// Fast Startup, the clock and BitLocker, when Windows stays on the computer.
fn adviseWindows(ui: *Ui, plan: plan_mod.Plan, help: []const u8) !bool {
    if (plan.windows_kept.len == 0) return true;
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(ui.arena, .{ .text = "Windows or NTFS data stays on this computer:", .attr = warn });
    for (plan.windows_kept) |w| try lines.append(ui.arena, .{ .text = ui.fmt("  {s}", .{w}), .attr = warn });
    try lines.append(ui.arena, .{ .text = "" });
    for (windows.keep_advice) |t| try lines.append(ui.arena, .{ .text = t });
    return viewer(ui, "Keeping Windows", lines.items, help);
}

const windows_phrase = "erase windows";

/// The separate question for a plan that destroys Windows or NTFS data, before the usual one.
/// True when there is nothing of that kind.
fn confirmWindows(ui: *Ui, plan: plan_mod.Plan) !bool {
    if (plan.windows_lost.len == 0) return true;
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(ui.arena, .{ .text = "This DESTROYS Windows, or data Windows uses:", .attr = danger });
    for (plan.windows_lost) |w| try lines.append(ui.arena, .{ .text = ui.fmt("  {s}", .{w}), .attr = danger });
    for ([_][]const u8{
        "",
        "Before going on:",
        "- Back up your files to another drive, and check the backup.",
        "- If BitLocker or device encryption is on, save the recovery key",
        "  somewhere other than this computer.",
        "",
        "To keep Windows instead, go back and install into unused space.",
    }) |t| try lines.append(ui.arena, .{ .text = t });
    if (!try viewer(ui, "Windows will be destroyed", lines.items, "Up/Down: scroll   Enter: continue   Esc: back")) return false;
    const prompt = ui.fmt("To destroy what was listed, type {s} and press Enter.", .{windows_phrase});
    return (try input(ui, "Destroy Windows?", prompt, "", .{ .expect = windows_phrase, .mismatch = "That is not the phrase." })) != null;
}

const boot_code_phrase = "replace boot code";

/// The separate question for a BIOS boot loader on a disk that keeps Windows or NTFS data.
fn confirmBootCode(ui: *Ui, plan: plan_mod.Plan) !bool {
    if (plan.boot_code_risk.len == 0) return true;
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(ui.arena, .{ .text = "The boot loader REPLACES this disk's startup code. These stay on it:", .attr = danger });
    for (plan.boot_code_risk) |w| try lines.append(ui.arena, .{ .text = ui.fmt("  {s}", .{w}), .attr = danger });
    for ([_][]const u8{
        "",
        "If Windows starts from this disk in BIOS (legacy) mode, it may no",
        "longer start, even though its files are kept. This system's boot menu",
        "may not list it. Have Windows recovery media and a backup ready.",
        "",
        "On a disk that only holds data, there is no Windows startup to lose.",
    }) |t| try lines.append(ui.arena, .{ .text = t });
    if (!try viewer(ui, "Windows may not start", lines.items, "Up/Down: scroll   Enter: continue   Esc: back")) return false;
    const prompt = ui.fmt("To replace the startup code, type {s} and press Enter.", .{boot_code_phrase});
    return (try input(ui, "Replace boot code?", prompt, "", .{ .expect = boot_code_phrase, .mismatch = "That is not the phrase." })) != null;
}

/// What the typed confirmation says. Partitions formatted on other disks are named, since the
/// name typed is only the target disk's.
fn confirmPrompt(ui: *Ui, disk: Disk, plan: plan_mod.Plan) ![]const u8 {
    if (plan.partitioning == .@"free-space")
        return ui.fmt("This adds a partition to /dev/{s} and installs to it. To go on, type the disk's name ({s}) and press Enter.", .{ disk.name, disk.name });
    const also = if (plan.other_formats.len == 0) "" else ui.fmt(" and FORMAT {s}", .{try std.mem.join(ui.arena, ", ", plan.other_formats)});
    return ui.fmt("This will erase data on /dev/{s}{s}. To go on, type the disk's name ({s}) and press Enter.", .{ disk.name, also, disk.name });
}

// ----------------------------------------------------------------- tests

fn testKeys(comptime s: []const u8) [s.len]Key {
    var out: [s.len]Key = undefined;
    for (s, 0..) |c, i| out[i] = .{ .char = c };
    return out;
}

test "free space is offered beside Windows and carries no partition choices" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-windows-free.json");
    // Down three times, Enter.
    const keys = [_]Key{ .down, .down, .down, .enter };
    var ui: Ui = .{ .gpa = std.testing.allocator, .arena = arena, .screen = try term.Screen.init(arena, 80, 24, false), .script = &keys };
    var d: Draft = .{ .disk = p.disks[0], .partitioning = .existing, .root = p.disks[0].partitions[2], .esp = p.disks[0].partitions[0], .format_esp = true, .user = "u", .root_pw = "a", .user_pw = "b" };
    try std.testing.expect(try screenPartitioning(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids, .cfdisk = false }, &d));
    try std.testing.expectEqual(answers_mod.Partitioning.@"free-space", d.partitioning);
    const a = try buildAnswers(&ui, &d, p);
    try std.testing.expect(a.root == null and a.esp == null and a.format_root and !a.format_esp);
    var q = a;
    q.bootloader = .grub;
    q.root_pw = .{ .hash = "$6$r$x" };
    q.user_pw = .{ .hash = "$6$u$x" };
    try std.testing.expect((try plan_mod.build(arena, p, q, test_ids)) == .plan);
}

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

fn testUi(gpa: Allocator, arena: Allocator, keys: []const Key) !Ui {
    return .{ .gpa = gpa, .arena = arena, .screen = try term.Screen.init(gpa, 80, 24, false), .script = keys };
}

test "full flow, automatic layout, ends at a typed confirmation" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");

    // checks Enter, disk (first = nvme0n1) Enter, auto Enter, hostname Enter, domain Enter,
    // root pw x2, user, user pw x2, timezone, keymap, summary Enter, confirm.
    // checks, boot mode, disk, partitioning, boot loader (default dklilo), root filesystem (default ext4), other
    // drives (the blank USB stick; Continue), hostname, domain
    const keys = [_]Key{ .enter, .enter, .enter, .enter, .enter, .enter, .enter, .enter, .enter } ++
        testKeys("rootpw") ++ [_]Key{.enter} ++ testKeys("rootpw") ++ [_]Key{.enter} ++
        testKeys("dakota") ++ [_]Key{.enter} ++
        testKeys("userpw") ++ [_]Key{.enter} ++ testKeys("userpw") ++ [_]Key{ .enter, .enter } ++
        [_]Key{ .enter, .enter, .enter } ++
        testKeys("nvme0n1") ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    const done = (try run(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids })).?;
    try std.testing.expectEqualStrings("nvme0n1", done.answers.disk);
    try std.testing.expectEqualStrings("dakota", done.answers.user);
    try std.testing.expectEqualStrings("rootpw", done.answers.root_pw.plain);
    try std.testing.expect(done.plan.steps.len > 20);
}

test "users: the first is an administrator; another user is added, standard or ticked" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    // Users list: Up to "Add another user". Bob: name, password, confirm; Enter. Carol: the same, then Down to the box,
    // Space ticks it, Enter. Then Continue.
    const keys = [_]Key{ .enter, .enter, .enter, .enter, .enter, .enter, .enter, .enter, .enter } ++
        testKeys("rootpw") ++ [_]Key{.enter} ++ testKeys("rootpw") ++ [_]Key{.enter} ++
        testKeys("dakota") ++ [_]Key{.enter} ++
        testKeys("userpw") ++ [_]Key{.enter} ++ testKeys("userpw") ++ [_]Key{.enter} ++
        [_]Key{ .up, .enter } ++
        testKeys("bob") ++ [_]Key{.enter} ++ testKeys("bobpw") ++ [_]Key{.enter} ++ testKeys("bobpw") ++ [_]Key{.enter} ++
        [_]Key{ .up, .enter } ++
        testKeys("carol") ++ [_]Key{.enter} ++ testKeys("carolpw") ++ [_]Key{.enter} ++ testKeys("carolpw") ++ [_]Key{ .down, .{ .char = ' ' }, .enter } ++
        [_]Key{ .enter, .enter, .enter, .enter } ++
        testKeys("nvme0n1") ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    const done = (try run(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids })).?;
    try std.testing.expect(done.answers.user_admin);
    try std.testing.expectEqual(@as(usize, 2), done.answers.extra_users.len);
    try std.testing.expectEqualStrings("bob", done.answers.extra_users[0].name);
    try std.testing.expect(!done.answers.extra_users[0].admin);
    try std.testing.expectEqualStrings("carolpw", done.answers.extra_users[1].pw.plain);
    try std.testing.expect(done.answers.extra_users[1].admin);
    var out: Io.Writer.Allocating = .init(arena);
    try done.plan.writeDryRun(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "useradd -R /run/dkrescue-install/target -m -G wheel,video,render") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "-G video,render") != null);
}

test "a tick list stays where it was after a tick" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var items: [40]Item = undefined;
    for (&items, 0..) |*it, i| it.* = .{ .label = try std.fmt.allocPrint(arena, "item {d}", .{i}) };
    // Down to item 25 (past the first screenful), tick it; then the list is shown again at item 25 and ticked again.
    const keys = downs(25) ++ [_]Key{ .{ .char = ' ' }, .{ .char = ' ' } };
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    var top: usize = 0;
    try std.testing.expectEqual(@as(?usize, 25), try tickMenu(&ui, "t", "", &items, 0, &top));
    const first = top;
    try std.testing.expect(first > 0);
    try std.testing.expectEqual(@as(?usize, 25), try tickMenu(&ui, "t", "", &items, 25, &top));
    try std.testing.expectEqual(first, top);
}

test "timezone picker: typing narrows the list, Enter picks, words may be in any case" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const zones = [_][]const u8{ "America/Chicago", "America/New_York", "Asia/Tokyo", "Europe/Berlin", "Europe/London", "UTC" };
    // "new york", Enter.
    const typed = testKeys("New York") ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &typed);
    defer ui.screen.deinit(gpa);
    try std.testing.expectEqualStrings("America/New_York", (try zonePicker(&ui, &zones, "UTC")).?);
    // No typing: it starts on the current zone; Up moves to the one before.
    var ui3 = try testUi(gpa, arena, &[_]Key{ .up, .enter });
    defer ui3.screen.deinit(gpa);
    try std.testing.expectEqualStrings("Asia/Tokyo", (try zonePicker(&ui3, &zones, "Europe/Berlin")).?);
    // Nothing matches: Enter does nothing; Backspace brings the list back.
    const none = testKeys("zzz") ++ [_]Key{ .enter, .backspace, .backspace, .backspace, .enter };
    var ui4 = try testUi(gpa, arena, &none);
    defer ui4.screen.deinit(gpa);
    try std.testing.expectEqualStrings("America/Chicago", (try zonePicker(&ui4, &zones, "")).?);
}

test "Esc goes back one screen at a time" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    // checks, boot mode, disk, partitioning, boot loader, root filesystem, hostname; Esc back through each of
    // them to the checks; Esc quits.
    const keys = [_]Key{ .enter, .enter, .enter, .enter, .enter, .enter, .enter, .esc, .esc, .esc, .esc, .esc, .esc, .esc, .esc };
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    const done = try run(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids });
    try std.testing.expect(done == null);
    try std.testing.expectEqual(keys.len, ui.script_i);
}

test "ineligible disks are shown with a reason" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    var ui = try testUi(gpa, arena, &[_]Key{ .enter, .enter });
    defer ui.screen.deinit(gpa);
    _ = run(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids }) catch |e| {
        try std.testing.expectEqual(error.ScriptEnded, e);
    };
    const t = try ui.screen.toText(gpa);
    defer gpa.free(t);
    try std.testing.expect(std.mem.indexOf(u8, t, "holds the live medium") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "has a mounted partition") != null);
}

test "choosing BIOS on a UEFI boot makes a BIOS install and says so" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    // checks, boot mode (down: BIOS), disk, partitioning, boot loader, root filesystem, other drives, hostname, domain
    const keys = [_]Key{ .enter, .down, .enter, .enter, .enter, .enter, .enter, .enter, .enter, .enter } ++
        testKeys("rootpw") ++ [_]Key{.enter} ++ testKeys("rootpw") ++ [_]Key{.enter} ++
        testKeys("dakota") ++ [_]Key{.enter} ++
        testKeys("userpw") ++ [_]Key{.enter} ++ testKeys("userpw") ++ [_]Key{ .enter, .enter } ++
        [_]Key{ .enter, .enter, .enter } ++
        testKeys("nvme0n1") ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    const done = (try run(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids })).?;
    try std.testing.expectEqual(answers_mod.FirmwareChoice.bios, done.answers.firmware);
    var w: Io.Writer.Allocating = .init(arena);
    try done.plan.writeDryRun(&w.writer);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "dklilo install-bios --yes /dev/nvme0n1") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "install-uefi") == null);
}

test "the mount points screen: add a formatted /home, set root options, continue" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-sata-fdisk.json");
    var disk = p.findDisk("sda").?;
    var parts: std.ArrayList(Partition) = .empty;
    try parts.appendSlice(arena, disk.partitions);
    try parts.append(arena, .{ .name = "sda3", .path = "/dev/sda3", .number = 3, .size = 1 << 30 });
    disk.partitions = parts.items;
    p.disks = try arena.dupe(Disk, &.{disk});
    var d: Draft = .{ .disk = disk, .partitioning = .existing, .root = disk.partitions[1], .esp = disk.partitions[0] };
    // Add (2nd item); the only free partition; "/etc" is refused until fixed; format; ext4; no options.
    // Then the root's options, then Continue (the cursor starts back on the row last used).
    const keys = [_]Key{ .down, .enter, .enter } ++ testKeys("/etc") ++ [_]Key{.enter} ++ [_]Key{ .backspace, .backspace, .backspace } ++ testKeys("home") ++
        [_]Key{ .enter, .enter, .enter, .enter } ++
        [_]Key{ .down, .enter } ++ testKeys("noatime") ++ [_]Key{.enter} ++ [_]Key{ .up, .up, .enter };
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    try std.testing.expect(try screenMounts(&ui, p, &d));
    try std.testing.expectEqual(keys.len, ui.script_i);
    try std.testing.expectEqual(@as(usize, 1), d.mounts.len);
    try std.testing.expectEqualStrings("/home", d.mounts[0].at);
    try std.testing.expectEqualStrings("/dev/sda3", d.mounts[0].device);
    try std.testing.expect(d.mounts[0].format and d.mounts[0].options == null);
    try std.testing.expectEqualStrings("noatime", d.root_options.?);
    // Choosing that partition as the root afterwards drops its mount point.
    d.root = disk.partitions[2];
    var again = try testUi(gpa, arena, &[_]Key{.enter});
    defer again.screen.deinit(gpa);
    try std.testing.expect(try screenMounts(&again, p, &d));
    try std.testing.expectEqual(@as(usize, 0), d.mounts.len);
}

test "the mount points screen: a partition cfdisk typed Linux swap is offered as swap and formatted with mkswap" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-sata-fdisk.json");
    var disk = p.findDisk("sda").?;
    var parts: std.ArrayList(Partition) = .empty;
    try parts.appendSlice(arena, disk.partitions);
    // cfdisk sets the type only: no swap signature, so keeping it is not offered.
    try parts.append(arena, .{ .name = "sda3", .path = "/dev/sda3", .number = 3, .size = 1 << 30, .parttype = "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f" });
    disk.partitions = parts.items;
    p.disks = try arena.dupe(Disk, &.{disk});
    var d: Draft = .{ .disk = disk, .partitioning = .existing, .root = disk.partitions[1], .esp = disk.partitions[0] };
    // Add; the only free partition; "swap" is filled in; format (preselected); then Continue.
    const keys = [_]Key{ .down, .enter, .enter, .enter, .enter, .up, .enter };
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    try std.testing.expect(try screenMounts(&ui, p, &d));
    try std.testing.expectEqual(keys.len, ui.script_i);
    try std.testing.expectEqual(@as(usize, 1), d.mounts.len);
    try std.testing.expectEqualStrings("swap", d.mounts[0].at);
    try std.testing.expectEqualStrings("/dev/sda3", d.mounts[0].device);
    try std.testing.expect(d.mounts[0].format and d.mounts[0].options == null);
}

test "another root filesystem drops the options typed for the old one" {
    var d: Draft = .{ .root_fs = .btrfs, .root_options = "compress=zstd" };
    setRootFs(&d, .btrfs);
    try std.testing.expectEqualStrings("compress=zstd", d.root_options.?);
    setRootFs(&d, .ext4);
    try std.testing.expect(d.root_options == null);
}

test "not root is fatal on the checks screen" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    var ui = try testUi(gpa, arena, &[_]Key{.enter});
    defer ui.screen.deinit(gpa);
    const done = try run(&ui, p, .{ .is_root = false, .dry_run = false, .ids = test_ids });
    try std.testing.expect(done == null);
    const t = try ui.screen.toText(gpa);
    defer gpa.free(t);
    try std.testing.expect(std.mem.indexOf(u8, t, "can't continue") != null);
}

fn downs(comptime n: usize) [n]Key {
    return @splat(.down);
}

test "the screen after the services: SSH only when sshd is ticked, then only SELinux" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var ui = try testUi(gpa, arena, &[_]Key{});
    defer ui.screen.deinit(gpa);
    var d: Draft = .{ .ssh = .{} };
    // The fixture has sshd off: no SSH screen, and earlier SSH answers are dropped.
    try std.testing.expectEqual(Scr.other, next(&ui, p, &d, .services));
    try std.testing.expect(d.ssh == null);
    d.svc_on = try arena.alloc(bool, p.services.len);
    for (p.services, 0..) |sv, i| d.svc_on[i] = sv.enabled or std.mem.eql(u8, sv.name, "sshd");
    try std.testing.expectEqual(Scr.ssh, next(&ui, p, &d, .services));
    // Without SELinux there is nothing left to ask, firewalld or not.
    p.selinux = false;
    try std.testing.expect(next(&ui, p, &d, .ssh) != .other);
}

const test_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@host";

test "full flow with services, ssh and network screens: manual network, key paste, confirm" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-services.json");
    // checks, boot mode, disk, auto, hostname, domain "lab.test", root pw x2, user, user pw x2, timezone, keymap,
    // network: Manual (nothing) = 3rd item (Guided, Copy, Manual), then the services list: the
    // cursor starts on dbus (the first that can be switched; the network services are greyed out), Down
    // goes to sshd, Enter ticks it, Done is last;
    // ssh (straight to the settings, sshd being ticked): root no, password yes; keys: Paste (below Generate), a key,
    // which comes back ticked at the top, then Done (five rows further down); SELinux as the image has it; summary;
    // confirm.
    const keys = [_]Key{ .enter, .enter, .enter, .enter, .enter, .enter, .enter, .enter } ++ testKeys("lab.test") ++ [_]Key{.enter} ++
        testKeys("rootpw") ++ [_]Key{.enter} ++ testKeys("rootpw") ++ [_]Key{.enter} ++
        testKeys("dakota") ++ [_]Key{.enter} ++
        testKeys("userpw") ++ [_]Key{.enter} ++ testKeys("userpw") ++ [_]Key{ .enter, .enter } ++
        [_]Key{ .enter, .enter } ++
        downs(2) ++ [_]Key{.enter} ++
        [_]Key{ .down, .enter } ++ downs(11) ++ [_]Key{.enter} ++
        [_]Key{ .enter, .enter, .down, .enter } ++ testKeys(test_key) ++ [_]Key{.enter} ++ downs(5) ++ [_]Key{.enter} ++
        [_]Key{.enter} ++
        [_]Key{.enter} ++
        testKeys("nvme0n1") ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    const done = (try run(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids })).?;
    try std.testing.expectEqualStrings("lab.test", done.answers.domain.?);
    try std.testing.expectEqual(answers_mod.NetMode.manual, done.answers.network.?.mode);
    try std.testing.expect(done.answers.ssh != null);
    try std.testing.expectEqual(answers_mod.RootLogin.no, done.answers.ssh.?.root_login);
    try std.testing.expectEqual(@as(usize, 1), done.answers.ssh.?.authorized_keys.len);
    try std.testing.expectEqualStrings(test_key, done.answers.ssh.?.authorized_keys[0]);
    try std.testing.expectEqual(@as(usize, 1), done.answers.services_enable.len);
    try std.testing.expectEqualStrings("sshd", done.answers.services_enable[0]);
    var w: Io.Writer.Allocating = .init(arena);
    try done.plan.writeDryRun(&w.writer);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "left unconfigured") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "PermitRootLogin no") != null);
}

fn repeated(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

test "long non-ASCII input scrolls by characters and keeps the cursor in place" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    var ui = try testUi(gpa, st.allocator(), &[_]Key{.enter});
    defer ui.screen.deinit(gpa);
    const long = comptime repeated("é€", 60);
    try std.testing.expectEqualStrings(long, (try input(&ui, "t", "word-without-spaces-" ++ comptime repeated("é", 100), long, .{})).?);
    try std.testing.expect(ui.screen.cursor.?.x < ui.screen.w);
}

test "Enter on a menu with nothing to choose does nothing" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    var ui = try testUi(gpa, st.allocator(), &[_]Key{ .enter, .down, .enter, .esc });
    defer ui.screen.deinit(gpa);
    const items = [_]Item{.{ .label = "only the live USB", .enabled = false }};
    try std.testing.expectEqual(@as(?usize, null), try menu(&ui, "Disk", "", &items, 0));
}

test "choosing a disk forgets the earlier disk's partition choices" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "bios-mbr-fdisk.json");
    var ui = try testUi(gpa, arena, &[_]Key{ .enter, .enter, .esc });
    defer ui.screen.deinit(gpa);
    var d: Draft = .{ .disk = p.disks[0], .partitioning = .existing, .set_bios_boot_type = true, .set_esp_type = true, .format_esp = true, .user = "u", .root_pw = "a", .user_pw = "b" };
    try std.testing.expect(try screenDisk(&ui, p, &d));
    try std.testing.expect(!d.set_bios_boot_type and !d.set_esp_type and !d.format_esp);
    d.root = d.disk.?.partitions[0];
    // This used to panic building the summary.
    try std.testing.expect((try screenSummary(&ui, p, .{ .is_root = true, .dry_run = true, .ids = test_ids }, &d)) == null);
}

test "with only WiFi, Esc leaves the DNS screen and then the network screens" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.net_ifaces = &.{.{ .name = "wlan0", .wireless = true }};
    var ui = try testUi(gpa, arena, &[_]Key{ .enter, .esc, .esc });
    defer ui.screen.deinit(gpa);
    var d: Draft = .{};
    try std.testing.expect(!try screenNetwork(&ui, &p, &d));
}

test "network hub: set up one interface of several, the others keep the default, and it is remembered" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.net_ifaces = &.{ .{ .name = "eth0" }, .{ .name = "eth1" } };
    var keys: std.ArrayList(Key) = .empty;
    // Guided; eth1; Static; address; no gateway; then Done (eth0, eth1, DNS, Done).
    try keys.appendSlice(arena, &.{ .enter, .down, .enter, .down, .enter });
    for ("10.0.0.5/24") |c| try keys.append(arena, .{ .char = c });
    try keys.appendSlice(arena, &.{ .enter, .enter, .down, .down, .enter });
    var ui = try testUi(gpa, arena, keys.items);
    defer ui.screen.deinit(gpa);
    var d: Draft = .{};
    try std.testing.expect(try screenNetwork(&ui, &p, &d));
    const n = d.network.?;
    try std.testing.expectEqual(@as(usize, 1), n.ifaces.len);
    try std.testing.expectEqualStrings("eth1", n.ifaces[0].name);
    try std.testing.expectEqualStrings("10.0.0.5/24", n.ifaces[0].address.?);
    // Back in the screen, the choice is still there: Guided, Done keeps it.
    var ui2 = try testUi(gpa, arena, &[_]Key{ .enter, .down, .down, .down, .enter });
    defer ui2.screen.deinit(gpa);
    try std.testing.expect(try screenNetwork(&ui2, &p, &d));
    try std.testing.expectEqual(@as(usize, 1), d.network.?.ifaces.len);
}

test "Ctrl-C at a failed soft step stops the install" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    var screen_ui = try testUi(gpa, st.allocator(), &[_]Key{});
    defer screen_ui.screen.deinit(gpa);
    var progress: Progress = .{ .ui = &screen_ui, .steps = &.{} };
    const failure: execute.Failure = .{ .index = 0, .desc = "d", .text = "t", .reason = "r", .tail = &.{} };
    // A scripted key list stands in for the terminal: Q stops, Enter goes on.
    screen_ui.script = &.{.{ .char = 'q' }};
    try std.testing.expect(!Progress.onSoftFail(&progress, failure));
    screen_ui.script = &.{ .ctrl_c, .enter };
    screen_ui.script_i = 0;
    try std.testing.expect(!Progress.onSoftFail(&progress, failure));
}

test "choosing no extra packages forgets a repository the screens mounted" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-nvme-blank.json");
    p.repo = .{ .root = "/mnt/cdrom", .dir = "/mnt/cdrom/apks/x86_64", .rel_dir = "apks/x86_64", .index = "Packages.adb", .mounted_dev = "/dev/sr1" };
    var ui = try testUi(gpa, arena, &[_]Key{.enter});
    defer ui.screen.deinit(gpa);
    var d: Draft = .{ .packages = &.{"curl"}, .keep_repo = true };
    try std.testing.expect(try screenRepoPick(&ui, &p, .{ .is_root = true, .dry_run = true, .ids = test_ids }, &d));
    try std.testing.expect(p.repo == null and d.packages.len == 0 and !d.keep_repo);
}

test "services: conflicting ones are red, and unticking selinux is SELinux disabled" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    p.selinux = true;
    var svcs = [_]probe_mod.Service{ .{ .name = "selinux" }, .{ .name = "chronyd", .enabled = true }, .{ .name = "ntpd", .enabled = true } };
    p.services = &svcs;
    // Untick selinux, go to Done, keep the two that conflict.
    var ui = try testUi(gpa, arena, &([_]Key{.enter} ++ downs(3) ++ [_]Key{ .enter, .up, .enter }));
    defer ui.screen.deinit(gpa);
    var d: Draft = .{};
    try std.testing.expect(try screenServices(&ui, p, &d));
    try std.testing.expect(!d.svc_on[0]);
    try std.testing.expectEqual(answers_mod.SelinuxMode.disabled, d.selinux.?);
    const items = try serviceItems(&ui, p, &d);
    try std.testing.expect(!items[0].bad and items[0].enabled and items[1].bad and items[2].bad);
    // The list as drawn has red cells.
    ui.script = &.{.esc};
    ui.script_i = 0;
    try std.testing.expect(!try screenServices(&ui, p, &d));
    var red = false;
    for (ui.screen.cells) |c| if (c.attr.fg == .red) {
        red = true;
    };
    try std.testing.expect(red);
    // Choosing a mode on the SELinux screen ticks the service again.
    ui.script = &.{ .up, .up, .enter };
    ui.script_i = 0;
    try std.testing.expect(try screenOther(&ui, p, &d));
    try std.testing.expectEqual(answers_mod.SelinuxMode.permissive, d.selinux.?);
    try std.testing.expect(d.svc_on[0]);
}

test "the encryption screen: offered for the whole disk with dklilo, passphrase typed twice" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "uefi-services.json");
    var d: Draft = .{};
    try std.testing.expect(!mayEncrypt(p, &d));
    p.luks = true;
    try std.testing.expect(mayEncrypt(p, &d));
    d.partitioning = .existing;
    try std.testing.expect(!mayEncrypt(p, &d));
    d.partitioning = .auto;
    const keys = [_]Key{ .up, .enter } ++ testKeys("longenough") ++ [_]Key{.enter} ++ testKeys("longenough") ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    var scr: Scr = .keymap;
    scr = next(&ui, p, &d, scr);
    try std.testing.expectEqual(Scr.encrypt, scr);
    try std.testing.expect(try screenEncrypt(&ui, &d));
    try std.testing.expectEqualStrings("longenough", d.passphrase.?);
}

test "a tiny terminal is clipped, not a crash" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    for ([_][2]u16{ .{ 1, 1 }, .{ 5, 3 }, .{ 19, 4 } }) |size| {
        var ui: Ui = .{ .gpa = gpa, .arena = st.allocator(), .screen = try term.Screen.init(gpa, size[0], size[1], false), .script = &.{ .page_up, .page_down, .esc, .esc, .esc } };
        defer ui.screen.deinit(gpa);
        const items = [_]Item{.{ .label = "one", .sub = "two lines" }};
        try std.testing.expect((try menu(&ui, "Title", "An introduction long enough to wrap", &items, 0)) == null);
        try std.testing.expect((try input(&ui, "Title", "Words to wrap here", "value", .{})) == null);
        const lines = [_]Line{ .{ .text = "a" }, .{ .text = "b" } };
        try std.testing.expect(!try viewer(&ui, "Title", &lines, "hint"));
    }
}

test "destroying Windows needs its own phrase before the disk's name" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "bios-sata-windows.json");
    const env: Env = .{ .is_root = true, .dry_run = true, .ids = test_ids };
    var d: Draft = .{ .disk = p.findDisk("sda").?, .user = "dakota", .root_pw = "a", .user_pw = "b" };

    // The disk's name is not the phrase: Esc, and nothing is returned.
    var wrong = try testUi(gpa, arena, &([_]Key{ .enter, .enter } ++ testKeys("sda") ++ [_]Key{ .enter, .esc }));
    defer wrong.screen.deinit(gpa);
    try std.testing.expect((try screenSummary(&wrong, p, env, &d)) == null);
    try std.testing.expectEqual(wrong.script.len, wrong.script_i);

    var right = try testUi(gpa, arena, &([_]Key{ .enter, .enter } ++ testKeys("erase windows") ++ [_]Key{.enter} ++ testKeys("sda") ++ [_]Key{.enter}));
    defer right.screen.deinit(gpa);
    const done = (try screenSummary(&right, p, env, &d)).?;
    try std.testing.expect(done.answers.erase_windows);
    try std.testing.expectEqual(@as(usize, 2), done.plan.windows_lost.len);
    try std.testing.expectEqual(right.script.len, right.script_i);
}

/// The fixture with the PARTUUIDs a manual install needs.
fn withPartuuids(arena: Allocator, p: *probe_mod.Probe) !void {
    const disks = try arena.dupe(probe_mod.Disk, p.disks);
    for (disks) |*d| {
        const parts = try arena.dupe(probe_mod.Partition, d.partitions);
        for (parts) |*q| q.partuuid = q.name;
        d.partitions = parts;
    }
    p.disks = disks;
}

test "replacing a Windows disk's BIOS startup code needs its own phrase" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    var p = try loadFixture(arena, "bios-sata-windows.json");
    try withPartuuids(arena, &p);
    const a: answers_mod.Answers = .{ .disk = "sda", .partitioning = .existing, .root = "sda2", .erase_windows = true, .replace_windows_boot_code = true, .root_pw = .{ .hash = "$6$r$x" }, .user = "dakota", .user_pw = .{ .hash = "$6$u$x" } };
    const plan = (try plan_mod.build(arena, p, a, test_ids)).plan;
    // The other phrase does not count.
    var wrong = try testUi(gpa, arena, &([_]Key{.enter} ++ testKeys("erase windows") ++ [_]Key{ .enter, .esc }));
    defer wrong.screen.deinit(gpa);
    try std.testing.expect(!try confirmBootCode(&wrong, plan));
    try std.testing.expectEqual(wrong.script.len, wrong.script_i);
    var right = try testUi(gpa, arena, &([_]Key{.enter} ++ testKeys("replace boot code") ++ [_]Key{.enter}));
    defer right.screen.deinit(gpa);
    try std.testing.expect(try confirmBootCode(&right, plan));
    try std.testing.expectEqual(right.script.len, right.script_i);
}

test "wrong confirmation is not accepted" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p = try loadFixture(arena, "uefi-nvme-blank.json");
    const plan = (try plan_mod.build(arena, p, .{ .disk = "nvme0n1", .partitioning = .auto, .root_pw = .{ .hash = "$6$r$x" }, .user = "dakota", .user_pw = .{ .hash = "$6$u$x" } }, test_ids)).plan;
    const disk = p.findDisk("nvme0n1").?;
    // Through the summary, then: nothing, a near miss, another disk's name. Only Esc gets out.
    for ([_][]const Key{
        &([_]Key{ .enter, .enter, .esc }),
        &([_]Key{.enter} ++ testKeys("nvme0n") ++ [_]Key{ .enter, .esc }),
        &([_]Key{.enter} ++ testKeys("sdc") ++ [_]Key{ .enter, .esc }),
    }) |keys| {
        var ui = try testUi(gpa, arena, keys);
        defer ui.screen.deinit(gpa);
        try std.testing.expect(!try confirmPlan(&ui, disk, plan));
        try std.testing.expectEqual(keys.len, ui.script_i);
    }
    var ui = try testUi(gpa, arena, &([_]Key{.enter} ++ testKeys("nvme0n1") ++ [_]Key{.enter}));
    defer ui.screen.deinit(gpa);
    try std.testing.expect(try confirmPlan(&ui, disk, plan));
    // The screens' own confirmation, after the summary.
    var d: Draft = .{ .disk = disk, .user = "dakota", .root_pw = "a", .user_pw = "b" };
    var wrong = try testUi(gpa, arena, &([_]Key{.enter} ++ testKeys("nvme0n1x") ++ [_]Key{ .enter, .esc }));
    defer wrong.screen.deinit(gpa);
    try std.testing.expect((try screenSummary(&wrong, p, .{ .is_root = true, .dry_run = true, .ids = test_ids }, &d)) == null);
    try std.testing.expectEqual(wrong.script.len, wrong.script_i);
}

test "browser: folders, then key files, then the rest; the filter; going up" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "keys", "Backup" }) |d| try tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "zeta.pub", "Alpha.txt", "authorized_keys", ".hidden.pub", "b.PUB" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
    const e = try listDirectory(arena, io, root);
    const want = [_][]const u8{ "Backup", "keys", ".hidden.pub", "authorized_keys", "zeta.pub", "Alpha.txt", "b.PUB" };
    for (want, e) |w, got| try std.testing.expectEqualStrings(w, got.name);
    // .hidden.pub is a key file too: it sorts with them, by name ('.' first).
    try std.testing.expectEqual(want.len, e.len);
    try std.testing.expect(e[0].dir and e[1].dir and !e[2].dir and e[2].key and e[3].key and !e[5].key);
    try std.testing.expectEqualStrings(".hidden.pub", e[2].name);
    try std.testing.expectEqualStrings("authorized_keys", e[3].name);
    try std.testing.expectEqualStrings("zeta.pub", e[4].name);
    try std.testing.expectEqualStrings("Alpha.txt", e[5].name);
    // Hidden only when the filter starts with a dot; a part of the name, case ignored.
    try std.testing.expect(!browseMatches(".hidden.pub", "") and browseMatches(".hidden.pub", ".h"));
    try std.testing.expect(browseMatches("zeta.pub", "") and browseMatches("zeta.pub", "TA.P") and !browseMatches("zeta.pub", "alpha"));
    try std.testing.expectEqualStrings("/run/live", parentDir("/run/live/host"));
    try std.testing.expectEqualStrings("/", parentDir("/run"));
    try std.testing.expectEqualStrings("/", parentDir("/"));
    try std.testing.expectEqualStrings("/run/live", parentDir("/run/live/host/"));
    try std.testing.expectEqualStrings("/a/b", try joinPath(arena, "/a", "b"));
    try std.testing.expectEqualStrings("/b", try joinPath(arena, "/", "b"));

    // The widget: it starts below "..", on Backup; Down to keys/, Enter goes in (onto me.pub), Enter takes it.
    try tmp.dir.writeFile(io, .{ .sub_path = "keys/me.pub", .data = "x" });
    const gpa = std.testing.allocator;
    var ui = try testUi(gpa, arena, &[_]Key{ .down, .enter, .enter });
    defer ui.screen.deinit(gpa);
    ui.io = io;
    try std.testing.expectEqualStrings(try joinPath(arena, root, "keys/me.pub"), (try browse(&ui, "t", root, false)).?);
    // Choosing a folder: typing narrows the list to Backup (below "./" and ".."), Right opens it, Enter on "./" takes it.
    ui.script = &[_]Key{ .{ .char = 'b' }, .{ .char = 'A' }, .{ .char = 'c' }, .right, .enter };
    ui.script_i = 0;
    try std.testing.expectEqualStrings(try joinPath(arena, root, "Backup"), (try browse(&ui, "t", root, true)).?);
    // Backspace with nothing typed goes up; Esc leaves.
    ui.script = &[_]Key{ .backspace, .esc };
    ui.script_i = 0;
    try std.testing.expectEqual(@as(?[]const u8, null), try browse(&ui, "t", root, false));
}

test "key screen: pasted keys are ticked, duplicates collapse, unticked keys are not kept" {
    const gpa = std.testing.allocator;
    var st = std.heap.ArenaAllocator.init(gpa);
    defer st.deinit();
    const arena = st.allocator();
    const p0 = try loadFixture(arena, "uefi-services.json");
    var p = p0;
    const k2 = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 other@host";
    // Rows with no keys: Generate, Paste, Type a path, Browse, Mount, Done. Paste test_key: it comes back ticked as
    // row 0, the cursor staying on row 1 (now Generate). Down to Paste, paste k2 (row 1); Down to Paste again, paste
    // test_key's key with another comment (one row still). Up twice to k2, Space unticks it, Down six times to Done.
    const keys = [_]Key{ .down, .enter } ++ testKeys(test_key) ++ [_]Key{ .enter, .down, .enter } ++ testKeys(k2) ++ [_]Key{ .enter, .down, .enter } ++
        testKeys("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl again") ++ [_]Key{ .enter, .up, .up, .{ .char = ' ' } } ++ downs(6) ++ [_]Key{.enter};
    var ui = try testUi(gpa, arena, &keys);
    defer ui.screen.deinit(gpa);
    var d: Draft = .{};
    var s: answers_mod.Ssh = .{};
    try std.testing.expect(try screenKeys(&ui, &p, &d, &s));
    try std.testing.expectEqual(@as(usize, 1), s.authorized_keys.len);
    try std.testing.expectEqualStrings(test_key, s.authorized_keys[0]);
    try std.testing.expect(!s.generate_key);
    try std.testing.expectEqualStrings("ssh-ed25519 me@host", try keyLabel(arena, test_key));
    try std.testing.expectEqualStrings("ssh-ed25519", try keyLabel(arena, "ssh-ed25519 AAAA"));
}
