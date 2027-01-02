//! The user's choices, and the answers-file (TOML) parser.
//! Implements SPEC.md 5.3, 5.4, 6.1 and 7.
//!
//! File format: TOML, one table per section. The complete, commented example is
//! tests/auto/example.toml (also in docs/AUTOINSTALL.md). Sections:
//!
//!     [install]     disk, partitioning ("auto", "free-space" or "existing"), firmware, root_fs, bootloader,
//!                   confirm_erase, when_done
//!     [partitions]  root, esp, bios_boot, format_esp, set_esp_type, set_bios_boot_type, root_options,
//!                   and one [[partitions.mount]] (device, at, format, fs, options) per extra mount
//!                   (at = "swap": swap space, with existing partitions)
//!     [system]      hostname, domain, root_hash, user, user_hash, user_admin, timezone, keymap,
//!                   ntp, firewall, selinux
//!     [[users]]     name, hash, admin: one per further user
//!     [services]    enable = ["name"], disable = ["name"]
//!     [ssh]         enable, root_login, password_auth, authorized_keys = [..], generate_key,
//!                   key_backup, allow_lockout (authorized_key, one key, is still read)
//!     [network]     mode, copy, dns = [..], search, wifi_ssid, wifi_psk, wifi_hidden,
//!                   and one [[network.iface]] (name, kind, address, gateway) per interface
//!     [packages]    install = ["name"], keep_repo, trust_medium_key,
//!                   upgrade, online
//!     [post]        commands = ["sh -c command", ...]
//!
//! Passwords are crypt(3) hashes, never plain text. Unknown sections and keys
//! are errors. A syntax error reports line and column; a wrong value names its
//! section and key.

const std = @import("std");
const fs_mod = @import("fs.zig");
const mounts_mod = @import("mounts.zig");
const bl_mod = @import("bootloader.zig");
const toml = @import("toml");
const Allocator = std.mem.Allocator;

pub const Mount = mounts_mod.Mount;

/// How the disk is partitioned (manual `cfdisk` ends up as `existing`). `free-space` makes one
/// new root partition where the disk has room and leaves every other partition alone.
pub const Partitioning = enum { auto, @"free-space", existing };

/// Which kind of boot the new system is installed for: the one the live system
/// booted with, or BIOS whatever that was (a machine that can boot both ways).
pub const FirmwareChoice = enum { auto, bios };

/// A password as given: an answers file holds only hashes; the screens
/// hold what was typed and pass it to `chpasswd` on standard input.
pub const Password = union(enum) {
    /// crypt(3) hash, `openssl passwd -6` format.
    hash: []const u8,
    /// Typed at the screens. Never printed or logged.
    plain: []const u8,
};

/// How the network is set up (SPEC.md 5.x, network).
pub const NetMode = enum {
    /// Per-interface DHCP / static / disabled, WiFi, DNS.
    guided,
    /// Copy the live session's NetworkManager connection.
    copy,
    /// Configure nothing; the network services are switched off.
    manual,
    /// Configure by hand in a shell chrooted into the target, during the
    /// install. Unattended runs only record the intent (no shell is opened).
    @"manual-shell",
};

pub const IfaceKind = enum { dhcp, static, disabled };

pub const Iface = struct {
    name: []const u8,
    kind: IfaceKind = .dhcp,
    /// `address/prefix`, IPv4 or IPv6 (static only).
    address: ?[]const u8 = null,
    gateway: ?[]const u8 = null,
};

pub const Wifi = struct {
    ssid: []const u8,
    /// Never printed, logged or shown.
    psk: []const u8,
    hidden: bool = false,
};

pub const Network = struct {
    mode: NetMode = .guided,
    /// copy: file name in the live /etc/NetworkManager/system-connections.
    copy: ?[]const u8 = null,
    ifaces: []const Iface = &.{},
    dns: []const []const u8 = &.{},
    search: ?[]const u8 = null,
    wifi: ?Wifi = null,
};

fn ipv4(s: []const u8) bool {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |o| : (n += 1) {
        if (o.len == 0 or o.len > 3) return false;
        const v = std.fmt.parseInt(u16, o, 10) catch return false;
        if (v > 255) return false;
    }
    return n == 4;
}

fn ipv6(s: []const u8) bool {
    if (s.len < 2 or s.len > 45 or std.mem.count(u8, s, ":") < 2) return false;
    var dbl: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "::")) |at| : (i = at + 1) dbl += 1;
    if (dbl > 1) return false;
    var groups: usize = 0;
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |g| {
        if (g.len == 0) continue;
        if (g.len > 4) return false;
        for (g) |c| if (!std.ascii.isHex(c)) return false;
        groups += 1;
    }
    return if (dbl == 1) groups <= 7 else groups == 8;
}

/// An IPv4 or IPv6 address.
pub fn validIp(s: []const u8) bool {
    return ipv4(s) or ipv6(s);
}

/// `ADDRESS/PREFIX`.
pub fn validCidr(s: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return false;
    const addr = s[0..slash];
    const prefix = std.fmt.parseInt(u8, s[slash + 1 ..], 10) catch return false;
    if (ipv4(addr)) return prefix >= 1 and prefix <= 32;
    if (ipv6(addr)) return prefix >= 1 and prefix <= 128;
    return false;
}

pub fn isV6(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, ':') != null;
}

/// A kernel interface name.
pub fn validIfaceName(n: []const u8) bool {
    if (n.len == 0 or n.len > 15) return false;
    for (n) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return true;
}

/// 1-32 printable ASCII characters, no backslash or double quote (they would
/// need escaping in both NetworkManager and wpa_supplicant files).
pub fn validSsid(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |c| if (c < 0x20 or c > 0x7e or c == '\\' or c == '"') return false;
    return true;
}

/// A WPA passphrase: 8-63 printable ASCII characters, same restriction.
pub fn validPsk(s: []const u8) bool {
    if (s.len < 8 or s.len > 63) return false;
    for (s) |c| if (c < 0x20 or c > 0x7e or c == '\\' or c == '"') return false;
    return true;
}

/// What an autoinstall does at the end.
pub const WhenDone = enum { reboot, poweroff, shell };

pub const SelinuxMode = enum { permissive, enforcing, disabled };

pub const RootLogin = enum {
    no,
    @"prohibit-password",
    yes,
};

/// A user besides the first one (`Answers.user`).
pub const ExtraUser = struct {
    name: []const u8,
    pw: Password,
    /// In the wheel group, so it can use sudo.
    admin: bool = false,
};

/// The SSH screen's answers.
pub const Ssh = struct {
    /// Null: leave the service as the image has it.
    enable: ?bool = null,
    root_login: RootLogin = .no,
    password_auth: bool = true,
    /// Public key lines for the new user's authorized_keys, one per line, no two the same key.
    authorized_keys: []const []const u8 = &.{},
    /// Generate an ed25519 pair for the user and authorize it.
    generate_key: bool = false,
    /// A directory on the live system (a mounted stick) the generated pair is copied to, after it is made. A
    /// copy that fails is a warning: the install goes on, and the pair is still in the user's ~/.ssh.
    key_backup: ?[]const u8 = null,
    /// Accept `password_auth = false` with no key (locks everyone out of ssh).
    allow_lockout: bool = false,
};

/// A one-line OpenSSH public key: `type base64 [comment]`. The UI also runs
/// `ssh-keygen -l -f` on it; this catches what must never reach a file.
pub fn validPubKey(k: []const u8) bool {
    if (std.mem.indexOfAny(u8, k, "\n\r") != null) return false;
    var it = std.mem.tokenizeScalar(u8, k, ' ');
    const kind = it.next() orelse return false;
    const body = it.next() orelse return false;
    if (!(std.mem.startsWith(u8, kind, "ssh-") or std.mem.startsWith(u8, kind, "ecdsa-") or std.mem.startsWith(u8, kind, "sk-"))) return false;
    for (body) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '/' and c != '=') return false;
    return body.len >= 16;
}

/// Two key lines are the same key when their type and base64 are: the comment does not count.
pub fn sameKey(a: []const u8, b: []const u8) bool {
    var ia = std.mem.tokenizeAny(u8, a, " \t");
    var ib = std.mem.tokenizeAny(u8, b, " \t");
    for (0..2) |_| {
        const x = ia.next() orelse return false;
        const y = ib.next() orelse return false;
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

/// Appends `key` (trimmed) unless the list already has the same key. True when it was added.
pub fn addKey(arena: Allocator, list: *std.ArrayList([]const u8), key: []const u8) Allocator.Error!bool {
    const k = std.mem.trim(u8, key, " \t");
    for (list.items) |have| if (sameKey(have, k)) return false;
    try list.append(arena, k);
    return true;
}

/// The public key lines of a key file (a `.pub` file may hold several, as an authorized_keys file does): blank
/// lines, comments and lines that are not a plain OpenSSH key (an authorized_keys line with options) are skipped.
/// The slices point into `text`.
pub fn pubKeyLines(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#' or !validPubKey(l)) continue;
        try out.append(arena, l);
    }
    return out.items;
}

/// An absolute path with no control characters and no `..`, for the generated key's backup folder.
pub fn validBackupDir(d: []const u8) bool {
    if (d.len < 2 or d[0] != '/' or d.len > 1024) return false;
    for (d) |c| if (c < 0x20 or c == 0x7f) return false;
    var it = std.mem.tokenizeScalar(u8, d, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn validPubKeyTrimmed(k: []const u8) bool {
    return validPubKey(std.mem.trim(u8, k, " \t"));
}

/// Everything the user decides.
pub const Answers = struct {
    /// Kernel name of the target disk, e.g. "nvme0n1".
    disk: []const u8,
    partitioning: Partitioning,
    firmware: FirmwareChoice = .auto,
    /// The root filesystem (SPEC.md 5.3.4): ext4 by default.
    root_fs: fs_mod.Fs = .ext4,
    /// The boot loader (SPEC.md 5.6.8): dklilo by default.
    bootloader: bl_mod.Bootloader = .dklilo,
    /// Existing path: root partition, ESP and BIOS boot partition names.
    root: ?[]const u8 = null,
    esp: ?[]const u8 = null,
    bios_boot: ?[]const u8 = null,
    /// Free space only: the NTFS partition to shrink first, and by how much.
    shrink: ?[]const u8 = null,
    shrink_gib: u64 = 0,
    /// Existing path only: the root's fstab options (null: the filesystem's usual ones), and
    /// further partitions, on any disk, that the new system mounts.
    root_options: ?[]const u8 = null,
    mounts: []const mounts_mod.Mount = &.{},
    /// Existing path: format the root. Off: its filesystem and files stay, the system is
    /// copied over them, and `root_fs` is whatever the partition holds.
    format_root: bool = true,
    /// Format the (existing) ESP.
    format_esp: bool = false,
    /// Rewrite the partition type of the chosen ESP / BIOS boot partition.
    set_esp_type: bool = false,
    set_bios_boot_type: bool = false,
    hostname: []const u8 = "dkrescue",
    root_pw: Password,
    user: []const u8,
    user_pw: Password,
    /// The first user is in the wheel group (can use sudo).
    user_admin: bool = true,
    /// Further users, each with its own password and admin choice. The first user alone owns the ssh key.
    extra_users: []const ExtraUser = &.{},
    timezone: []const u8 = "UTC",
    keymap: ?[]const u8 = null,
    /// Encrypt the root with this passphrase (LUKS2); null: no encryption. Typed on the screens, or generated for
    /// `encrypt_public_key`: an answers file never holds it.
    encrypt_passphrase: ?[]const u8 = null,
    /// Answers file: encrypt, with a generated passphrase that only this SSH key's owner can read back.
    encrypt_public_key: ?[]const u8 = null,
    /// Also write the encrypted passphrase here (a path on the live system).
    encrypt_key_output: ?[]const u8 = null,
    /// The generated passphrase encrypted to `encrypt_public_key` (age, armored). Set by the program, not read.
    encrypted_passphrase: ?[]const u8 = null,
    /// dklilo: an extra boot menu entry that stops at a text login.
    text_login_entry: bool = false,
    /// Off: the new system is told not to take snapshots. The layout for them is made either way.
    system_snapshots: bool = true,
    /// Autoinstall: the disk (path, kernel name or by-id link) the file allows to be erased.
    confirm_erase: ?[]const u8 = null,
    /// Windows, BitLocker or NTFS volumes may be erased or formatted.
    erase_windows: bool = false,
    /// A BIOS boot loader may go on a disk that keeps Windows or NTFS data.
    replace_windows_boot_code: bool = false,
    when_done: WhenDone = .reboot,
    /// Commands run with `sh -c` in the new system, after configuration (soft).
    post: []const []const u8 = &.{},
    /// Domain name for /etc/hosts (host.domain); null: none.
    domain: ?[]const u8 = null,
    /// Null: the network screen was skipped; nothing is configured.
    network: ?Network = null,
    /// Null: as the image has it.
    ntp: ?bool = null,
    firewall: ?bool = null,
    selinux: ?SelinuxMode = null,
    /// Services to switch on or off (names from the image), on top of the above.
    services_enable: []const []const u8 = &.{},
    services_disable: []const []const u8 = &.{},
    /// Null: the SSH screen was not used; nothing about sshd is written.
    ssh: ?Ssh = null,
    /// Extra packages to install from the repository medium (empty: none).
    packages: []const []const u8 = &.{},
    /// Leave a (commented-out) line for the repository in the new system.
    keep_repo: bool = false,
    /// Accept a repository signed with a key the system does not already trust.
    trust_medium_key: bool = false,
    /// Upgrade everything already installed from the repository, before the packages are added.
    upgrade: bool = false,
    /// Take the packages (and the upgrade) from the live system's own repositories over the
    /// network, not from a medium. Needs a working network on the live system.
    online: bool = false,
};

/// Where and why parsing failed.
pub const Diag = struct {
    line: usize = 0,
    message: []const u8 = "",
};

/// RFC 1123 hostname: dot-separated labels of 1-63 letters, digits and
/// hyphens, none starting or ending with a hyphen; 253 characters at most.
pub fn validHostname(name: []const u8) bool {
    if (name.len == 0 or name.len > 253) return false;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |l| {
        if (l.len == 0 or l.len > 63) return false;
        if (l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

/// Why `s` can't be the disk passphrase, or null. Printable ASCII only: it is typed again at boot, before anything
/// that could compose other characters.
pub fn passphraseError(s: []const u8) ?[]const u8 {
    if (s.len < 8) return "Use at least 8 characters.";
    if (s.len > 128) return "Use at most 128 characters.";
    for (s) |c| if (c < 0x20 or c > 0x7e) return "Only plain letters, digits, punctuation and spaces.";
    return null;
}

/// 32 characters that are hard to mistake for each other, so each random byte picks one without bias.
const passphrase_alphabet = "abcdefghijkmnopqrstuvwxz23456789";

/// Random bytes `generatePassphrase` needs.
pub const passphrase_entropy = 30;

/// 30 characters (150 bits) in groups of five.
pub fn generatePassphrase(arena: Allocator, random: *const [passphrase_entropy]u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (random, 0..) |r, i| {
        if (i > 0 and i % 5 == 0) try out.append(arena, '-');
        try out.append(arena, passphrase_alphabet[r % passphrase_alphabet.len]);
    }
    return out.items;
}

test "a generated passphrase, and the keys an answers file may name" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    try std.testing.expectEqual(@as(usize, 32), passphrase_alphabet.len);
    const random: [passphrase_entropy]u8 = @splat(33);
    const pw = try generatePassphrase(arena, &random);
    try std.testing.expectEqualStrings("bbbbb-bbbbb-bbbbb-bbbbb-bbbbb-bbbbb", pw);
    try std.testing.expect(passphraseError(pw) == null);
    const system = "[system]\nroot_hash = \"$6$saltsalt$rootrootrootroot\"\nuser = \"u\"\nuser_hash = \"$6$saltsalt$useruseruseruser\"\n";
    const install = "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\n";
    const key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample me";
    var diag: Diag = .{};
    const a = try parse(arena, install ++ "encrypt_public_key = \"" ++ key ++ "\"\n" ++ system, &diag);
    try std.testing.expectEqualStrings(key, a.encrypt_public_key.?);
    try std.testing.expect(a.encrypt_passphrase == null);
    try std.testing.expect(std.meta.isError(parse(arena, install ++ "encrypt_public_key = \"ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHA\"\n" ++ system, &diag)));
    try std.testing.expect(std.meta.isError(parse(arena, install ++ "encrypt_passphrase = \"correct horse\"\n" ++ system, &diag)));
    try std.testing.expect(std.meta.isError(parse(arena, install ++ "encrypt_key_output = \"/x\"\n" ++ system, &diag)));
}

/// `useradd`'s default rule: `[a-z_][a-z0-9_-]*$?`, 32 characters at most.
pub fn validUsername(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    const body = if (name[name.len - 1] == '$') name[0 .. name.len - 1] else name;
    if (body.len == 0) return false;
    if (!(std.ascii.isLower(body[0]) or body[0] == '_')) return false;
    for (body[1..]) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// A crypt(3) hash such as `$6$salt$hash`. Rejects anything that is
/// obviously a plain-text password.
pub fn validHash(h: []const u8) bool {
    if (h.len < 8 or h[0] != '$' or h[h.len - 1] == '$') return false;
    // The characters of crypt(3) strings. A colon or newline would corrupt chpasswd's input.
    for (h) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "./$=,+-_", c) == null) return false;
    const second = std.mem.indexOfScalarPos(u8, h, 1, '$') orelse return false;
    if (second == 1) return false;
    return std.mem.indexOfScalarPos(u8, h, second + 1, '$') != null;
}

/// Zone names are relative paths under /usr/share/zoneinfo.
pub fn validTimezone(tz: []const u8) bool {
    if (tz.len == 0 or tz[0] == '/' or tz[0] == '.' or tz[tz.len - 1] == '/') return false;
    if (std.mem.indexOf(u8, tz, "..") != null) return false;
    for (tz) |c| if (!std.ascii.isAlphanumeric(c) and c != '/' and c != '_' and c != '-' and c != '+') return false;
    return true;
}

/// A keymap name `loadkeys` can find under /usr/share/keymaps: letters,
/// digits and `. _ - +`, not starting with `-` (it would read as an option).
pub fn validKeymap(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-' and c != '+') return false;
    return true;
}

/// A dinit service name: a file name in /etc/dinit.d.
pub fn validServiceName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-' or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '+' and c != '-' and c != '@') return false;
    return true;
}

/// An apk package name, as typed: letters, digits and `. _ + -`, not starting
/// with `-` (it would read as an option).
pub fn validPackageName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '+' and c != '-') return false;
    return true;
}

/// Parses an answers file (TOML). Strings are copied into `arena`. On
/// failure `diag.message` says what was wrong: the line and column for a
/// syntax error, the section and key for a wrong value.
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) !Answers {
    var tdiag: toml.Diagnostic = .{};
    const doc = toml.Document.parse(arena, text, .{}, &tdiag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.line = tdiag.line;
            return fail(diag, try std.fmt.allocPrint(arena, "column {d}: {s}", .{ tdiag.column, tdiag.message }));
        },
    };
    const root = doc.root;
    var p: Parser = .{ .arena = arena, .diag = diag };
    try p.only(root, &.{ "install", "partitions", "system", "users", "services", "ssh", "network", "packages", "post" }, "");

    var a: Answers = .{
        .disk = "",
        .partitioning = .auto,
        .root_pw = .{ .hash = "" },
        .user = "",
        .user_pw = .{ .hash = "" },
    };

    const install = try p.section(root, "install") orelse return fail(diag, "[install] is required");
    try p.only(install, &.{ "disk", "partitioning", "firmware", "root_fs", "bootloader", "confirm_erase", "erase_windows", "replace_windows_boot_code", "when_done", "text_login_entry", "system_snapshots", "encrypt_public_key", "encrypt_key_output" }, "install");
    a.disk = try p.str(install, "install", "disk") orelse return fail(diag, "[install] disk is required");
    a.partitioning = try p.enumv(Partitioning, install, "install", "partitioning", "auto, free-space or existing") orelse
        return fail(diag, "[install] partitioning is required");
    if (try p.str(install, "install", "confirm_erase")) |v| {
        if (v.len == 0 or v[0] != '/' and !validIfaceName(v)) return fail(diag, "confirm_erase must be a device path or a kernel name");
        a.confirm_erase = v;
    }
    if (try p.boolean(install, "install", "erase_windows")) |v| a.erase_windows = v;
    if (try p.boolean(install, "install", "replace_windows_boot_code")) |v| a.replace_windows_boot_code = v;
    if (try p.boolean(install, "install", "text_login_entry")) |v| a.text_login_entry = v;
    if (try p.boolean(install, "install", "system_snapshots")) |v| a.system_snapshots = v;
    if (try p.str(install, "install", "encrypt_public_key")) |v| {
        // What `age` encrypts to; it refuses ecdsa and hardware (sk-) keys.
        if (!validPubKey(v) or !(std.mem.startsWith(u8, v, "ssh-ed25519 ") or std.mem.startsWith(u8, v, "ssh-rsa ")))
            return fail(diag, "[install] encrypt_public_key must be an ssh-ed25519 or ssh-rsa public key line");
        a.encrypt_public_key = v;
    }
    if (try p.str(install, "install", "encrypt_key_output")) |v| {
        if (a.encrypt_public_key == null) return fail(diag, "[install] encrypt_key_output goes with encrypt_public_key");
        if (v.len < 2 or v[0] != '/') return fail(diag, "[install] encrypt_key_output must be an absolute path");
        a.encrypt_key_output = v;
    }
    if (try p.enumv(WhenDone, install, "install", "when_done", "reboot, poweroff or shell")) |v| a.when_done = v;
    if (try p.enumv(FirmwareChoice, install, "install", "firmware", "auto or bios")) |v| a.firmware = v;
    if (try p.enumv(fs_mod.Fs, install, "install", "root_fs", "ext4, ext3, ext2, btrfs, xfs or zfs")) |v| a.root_fs = v;
    if (try p.enumv(bl_mod.Bootloader, install, "install", "bootloader", "dklilo, grub or systemd-boot")) |v| a.bootloader = v;

    if (try p.section(root, "partitions")) |t| {
        try p.only(t, &.{ "root", "esp", "bios_boot", "format_root", "format_esp", "set_esp_type", "set_bios_boot_type", "root_options", "shrink", "shrink_gib", "mount" }, "partitions");
        a.root_options = try p.str(t, "partitions", "root_options");
        if (a.root_options) |o| if (mounts_mod.optionsError(o) != null) return fail(diag, "invalid root_options (comma-separated, no spaces)");
        a.mounts = try parseMounts(arena, &p, t);
        a.root = try p.str(t, "partitions", "root");
        a.esp = try p.str(t, "partitions", "esp");
        a.bios_boot = try p.str(t, "partitions", "bios_boot");
        a.shrink = try p.str(t, "partitions", "shrink");
        if (t.get("shrink_gib")) |v| switch (v) {
            .integer => |n| {
                if (n < 1) return fail(diag, "[partitions] shrink_gib must be 1 or more");
                a.shrink_gib = @intCast(n);
            },
            else => return fail(diag, "[partitions] shrink_gib must be a number of GiB"),
        };
        if (try p.boolean(t, "partitions", "format_root")) |v| a.format_root = v;
        if (try p.boolean(t, "partitions", "format_esp")) |v| a.format_esp = v;
        if (try p.boolean(t, "partitions", "set_esp_type")) |v| a.set_esp_type = v;
        if (try p.boolean(t, "partitions", "set_bios_boot_type")) |v| a.set_bios_boot_type = v;
    }

    const sys = try p.section(root, "system") orelse return fail(diag, "[system] is required");
    try p.only(sys, &.{ "hostname", "domain", "root_hash", "user", "user_hash", "user_admin", "timezone", "keymap", "ntp", "firewall", "selinux" }, "system");
    if (try p.str(sys, "system", "hostname")) |v| {
        if (!validHostname(v)) return fail(diag, "invalid hostname");
        a.hostname = v;
    }
    if (try p.str(sys, "system", "domain")) |v| {
        if (!validHostname(v)) return fail(diag, "invalid domain");
        a.domain = v;
    }
    const root_hash = try p.str(sys, "system", "root_hash") orelse return fail(diag, "[system] root_hash is required");
    if (!validHash(root_hash)) return fail(diag, "root_hash is not a crypt hash (passwords are never plain text)");
    a.root_pw = .{ .hash = root_hash };
    a.user = try p.str(sys, "system", "user") orelse return fail(diag, "[system] user is required");
    if (!validUsername(a.user)) return fail(diag, "invalid user name");
    const user_hash = try p.str(sys, "system", "user_hash") orelse return fail(diag, "[system] user_hash is required");
    if (!validHash(user_hash)) return fail(diag, "user_hash is not a crypt hash (passwords are never plain text)");
    a.user_pw = .{ .hash = user_hash };
    if (try p.boolean(sys, "system", "user_admin")) |v| a.user_admin = v;
    if (root.get("users")) |v| {
        const shape = "users must be an array of tables: [[users]]";
        const arr = switch (v) {
            .array => |x| x,
            else => return fail(diag, shape),
        };
        var list: std.ArrayList(ExtraUser) = .empty;
        for (arr.items.items) |item| {
            const it = switch (item) {
                .table => |x| x,
                else => return fail(diag, shape),
            };
            try p.only(it, &.{ "name", "hash", "admin" }, "users");
            const name = try p.str(it, "users", "name") orelse return fail(diag, "[[users]] needs a name");
            if (!validUsername(name)) return fail(diag, "invalid user name in [[users]]");
            if (std.mem.eql(u8, name, a.user) or std.mem.eql(u8, name, "root")) return fail(diag, "[[users]] repeats a user name (or is root)");
            for (list.items) |o| if (std.mem.eql(u8, o.name, name)) return fail(diag, "[[users]] repeats a user name");
            const hash = try p.str(it, "users", "hash") orelse return fail(diag, "[[users]] needs a hash");
            if (!validHash(hash)) return fail(diag, "[[users]] hash is not a crypt hash (passwords are never plain text)");
            const admin = try p.boolean(it, "users", "admin") orelse false;
            try list.append(arena, .{ .name = name, .pw = .{ .hash = hash }, .admin = admin });
        }
        a.extra_users = list.items;
    }
    if (try p.str(sys, "system", "timezone")) |v| {
        if (!validTimezone(v)) return fail(diag, "invalid timezone");
        a.timezone = v;
    }
    if (try p.str(sys, "system", "keymap")) |v| {
        if (!validKeymap(v)) return fail(diag, "invalid keymap name");
        a.keymap = v;
    }
    a.ntp = try p.boolean(sys, "system", "ntp");
    a.firewall = try p.boolean(sys, "system", "firewall");
    a.selinux = try p.enumv(SelinuxMode, sys, "system", "selinux", "permissive, enforcing or disabled");

    if (try p.section(root, "services")) |t| {
        try p.only(t, &.{ "enable", "disable" }, "services");
        a.services_enable = try p.strings(t, "services", "enable", validServiceName, "invalid service name");
        a.services_disable = try p.strings(t, "services", "disable", validServiceName, "invalid service name");
    }

    if (try p.section(root, "ssh")) |t| {
        try p.only(t, &.{ "enable", "root_login", "password_auth", "authorized_keys", "authorized_key", "generate_key", "key_backup", "allow_lockout" }, "ssh");
        var s: Ssh = .{};
        s.enable = try p.boolean(t, "ssh", "enable");
        if (try p.enumv(RootLogin, t, "ssh", "root_login", "no, prohibit-password or yes")) |v| s.root_login = v;
        if (try p.boolean(t, "ssh", "password_auth")) |v| s.password_auth = v;
        var keys: std.ArrayList([]const u8) = .empty;
        // The single key of older answers files is still read; with the list too, both count.
        if (try p.str(t, "ssh", "authorized_key")) |v| {
            if (!validPubKey(std.mem.trim(u8, v, " \t"))) return fail(diag, "authorized_key is not an OpenSSH public key line");
            _ = try addKey(arena, &keys, v);
        }
        for (try p.strings(t, "ssh", "authorized_keys", validPubKeyTrimmed, "not an OpenSSH public key line")) |v| _ = try addKey(arena, &keys, v);
        s.authorized_keys = keys.items;
        if (try p.boolean(t, "ssh", "generate_key")) |v| s.generate_key = v;
        if (try p.str(t, "ssh", "key_backup")) |v| {
            if (!s.generate_key) return fail(diag, "[ssh] key_backup goes with generate_key = true");
            if (!validBackupDir(v)) return fail(diag, "[ssh] key_backup must be an absolute directory path");
            s.key_backup = v;
        }
        if (try p.boolean(t, "ssh", "allow_lockout")) |v| s.allow_lockout = v;
        a.ssh = s;
    }

    if (try p.section(root, "network")) |t| {
        try p.only(t, &.{ "mode", "copy", "iface", "dns", "search", "wifi_ssid", "wifi_psk", "wifi_hidden" }, "network");
        var n: Network = .{};
        if (try p.enumv(NetMode, t, "network", "mode", "guided, copy, manual or manual-shell")) |v| n.mode = v;
        if (try p.str(t, "network", "copy")) |v| {
            if (v.len == 0 or std.mem.indexOfScalar(u8, v, '/') != null or v[0] == '.') return fail(diag, "invalid connection file name");
            n.copy = v;
        }
        if (t.get("iface")) |v| {
            const arr = switch (v) {
                .array => |x| x,
                else => return fail(diag, "[network] iface must be an array of tables: [[network.iface]]"),
            };
            var list: std.ArrayList(Iface) = .empty;
            for (arr.items.items) |item| {
                const it = switch (item) {
                    .table => |x| x,
                    else => return fail(diag, "[network] iface entries must be tables: [[network.iface]]"),
                };
                try p.only(it, &.{ "name", "kind", "address", "gateway" }, "network.iface");
                const name = try p.str(it, "network.iface", "name") orelse return fail(diag, "[[network.iface]] needs a name");
                if (!validIfaceName(name)) return fail(diag, "invalid interface name");
                var ifc: Iface = .{ .name = name };
                ifc.kind = try p.enumv(IfaceKind, it, "network.iface", "kind", "dhcp, static or disabled") orelse
                    return fail(diag, "[[network.iface]] needs kind = dhcp, static or disabled");
                const addr = try p.str(it, "network.iface", "address");
                const gw = try p.str(it, "network.iface", "gateway");
                if (ifc.kind == .static) {
                    const ad = addr orelse return fail(diag, "a static interface needs address = \"ADDRESS/PREFIX\"");
                    if (!validCidr(ad)) return fail(diag, "invalid ADDRESS/PREFIX");
                    ifc.address = ad;
                    if (gw) |g| {
                        if (!validIp(g) or isV6(g) != isV6(ad)) return fail(diag, "invalid gateway (same family as the address)");
                        ifc.gateway = g;
                    }
                } else if (addr != null or gw != null) return fail(diag, "address and gateway are only for kind = static");
                try list.append(arena, ifc);
            }
            n.ifaces = list.items;
        }
        n.dns = try p.strings(t, "network", "dns", validIp, "invalid DNS server address");
        if (try p.str(t, "network", "search")) |v| {
            if (!validHostname(v)) return fail(diag, "invalid search domain");
            n.search = v;
        }
        const ssid = try p.str(t, "network", "wifi_ssid");
        const psk = try p.str(t, "network", "wifi_psk");
        if (ssid) |v| if (!validSsid(v)) return fail(diag, "invalid SSID (1-32 printable characters, no backslash or quote)");
        if (psk) |v| if (!validPsk(v)) return fail(diag, "invalid WiFi passphrase (8-63 printable characters, no backslash or quote)");
        if ((ssid == null) != (psk == null)) return fail(diag, "[network] wifi_ssid and wifi_psk go together");
        if (ssid) |sid| n.wifi = .{ .ssid = sid, .psk = psk.?, .hidden = try p.boolean(t, "network", "wifi_hidden") orelse false };
        if (n.mode == .copy and n.copy == null) return fail(diag, "[network] mode = copy needs copy = FILE");
        a.network = n;
    }

    if (try p.section(root, "packages")) |t| {
        try p.only(t, &.{ "install", "keep_repo", "trust_medium_key", "upgrade", "online" }, "packages");
        a.packages = try p.strings(t, "packages", "install", validPackageName, "invalid package name");
        if (try p.boolean(t, "packages", "keep_repo")) |v| a.keep_repo = v;
        if (try p.boolean(t, "packages", "trust_medium_key")) |v| a.trust_medium_key = v;
        if (try p.boolean(t, "packages", "upgrade")) |v| a.upgrade = v;
        if (try p.boolean(t, "packages", "online")) |v| a.online = v;
    }

    if (try p.section(root, "post")) |t| {
        try p.only(t, &.{"commands"}, "post");
        a.post = try p.strings(t, "post", "commands", nonEmpty, "empty command");
    }

    if (a.partitioning != .existing and a.root_options != null) return fail(diag, "root_options is only for partitioning = \"existing\"");
    if (a.partitioning == .@"free-space" and (a.root != null or !a.format_root or a.format_esp))
        return fail(diag, "with partitioning = \"free-space\" only [partitions] esp and shrink can be set: the root is new, and the EFI System Partition is never formatted");
    if ((a.shrink == null) != (a.shrink_gib == 0)) return fail(diag, "[partitions] shrink and shrink_gib go together");
    if (a.shrink != null and a.partitioning != .@"free-space") return fail(diag, "[partitions] shrink is only for partitioning = \"free-space\"");
    if (a.partitioning == .existing and a.root == null) return fail(diag, "[partitions] root is required for existing partitioning");
    return a;
}

/// The `[[partitions.mount]]` tables.
fn parseMounts(arena: Allocator, p: *Parser, t: *const toml.Table) ![]const mounts_mod.Mount {
    const diag = p.diag;
    const v = t.get("mount") orelse return &.{};
    const shape = "[partitions] mount must be an array of tables: [[partitions.mount]]";
    const arr = switch (v) {
        .array => |x| x,
        else => return fail(diag, shape),
    };
    var list: std.ArrayList(mounts_mod.Mount) = .empty;
    const what = "partitions.mount";
    for (arr.items.items) |item| {
        const it = switch (item) {
            .table => |x| x,
            else => return fail(diag, shape),
        };
        try p.only(it, &.{ "device", "at", "format", "fs", "options" }, what);
        var m: mounts_mod.Mount = .{
            .device = try p.str(it, what, "device") orelse return fail(diag, "[[partitions.mount]] needs a device"),
            .at = try p.str(it, what, "at") orelse return fail(diag, "[[partitions.mount]] needs at = \"/DIRECTORY\" or at = \"swap\""),
        };
        if (mounts_mod.atError(m.at)) |why| return fail(diag, try std.fmt.allocPrint(arena, "[[partitions.mount]] at: {s}", .{why}));
        if (try p.boolean(it, what, "format")) |b| m.format = b;
        if (try p.enumv(fs_mod.Fs, it, what, "fs", "ext4, ext3, ext2, btrfs, xfs or zfs")) |f| {
            if (!m.format) return fail(diag, "[[partitions.mount]] fs is only used with format = true");
            if (mounts_mod.isSwap(m.at)) return fail(diag, "[[partitions.mount]] fs is not used with at = \"swap\" (format = true runs mkswap)");
            m.fs = f;
        }
        m.options = try p.str(it, what, "options");
        if (m.options) |o| if (mounts_mod.optionsError(o) != null) return fail(diag, "invalid mount options (comma-separated, no spaces)");
        try list.append(arena, m);
    }
    return list.items;
}

fn nonEmpty(s: []const u8) bool {
    return s.len != 0;
}

/// Reads typed values out of the parsed document, with errors that name the
/// section and key.
/// One `services.d` drop-in of the image: a `[services]` section as in an answers file.
pub const ServiceDefaults = struct { enable: []const []const u8 = &.{}, disable: []const []const u8 = &.{} };

pub fn parseServiceDefaults(arena: Allocator, text: []const u8, diag: *Diag) !ServiceDefaults {
    var tdiag: toml.Diagnostic = .{};
    const doc = toml.Document.parse(arena, text, .{}, &tdiag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diag, try std.fmt.allocPrint(arena, "line {d}: {s}", .{ tdiag.line, tdiag.message })),
    };
    var p: Parser = .{ .arena = arena, .diag = diag };
    try p.only(doc.root, &.{"services"}, "");
    const t = try p.section(doc.root, "services") orelse return .{};
    try p.only(t, &.{ "enable", "disable" }, "services");
    return .{
        .enable = try p.strings(t, "services", "enable", validServiceName, "invalid service name"),
        .disable = try p.strings(t, "services", "disable", validServiceName, "invalid service name"),
    };
}

const Parser = struct {
    arena: Allocator,
    diag: *Diag,

    fn bad(self: Parser, comptime fmt: []const u8, args: anytype) error{ BadAnswers, OutOfMemory } {
        return fail(self.diag, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    fn only(self: Parser, t: *const toml.Table, known: []const []const u8, what: []const u8) !void {
        for (t.entries.keys()) |k| {
            const ok = for (known) |n| {
                if (std.mem.eql(u8, k, n)) break true;
            } else false;
            if (ok) continue;
            if (what.len == 0) return self.bad("unknown section '{s}'", .{k});
            return self.bad("unknown key '{s}' in [{s}]", .{ k, what });
        }
    }

    fn section(self: Parser, t: *const toml.Table, name: []const u8) !?*const toml.Table {
        const v = t.get(name) orelse return null;
        return switch (v) {
            .table => |x| x,
            else => self.bad("'{s}' must be a [{s}] section", .{ name, name }),
        };
    }

    fn str(self: Parser, t: *const toml.Table, sec: []const u8, key: []const u8) !?[]const u8 {
        const v = t.get(key) orelse return null;
        return switch (v) {
            .string => |s| try self.arena.dupe(u8, s),
            else => self.bad("[{s}] {s} must be a string, not {s}", .{ sec, key, v.typeName() }),
        };
    }

    fn boolean(self: Parser, t: *const toml.Table, sec: []const u8, key: []const u8) !?bool {
        const v = t.get(key) orelse return null;
        return switch (v) {
            .boolean => |b| b,
            else => self.bad("[{s}] {s} must be true or false, not {s}", .{ sec, key, v.typeName() }),
        };
    }

    fn enumv(self: Parser, comptime E: type, t: *const toml.Table, sec: []const u8, key: []const u8, choices: []const u8) !?E {
        const s = try self.str(t, sec, key) orelse return null;
        return std.meta.stringToEnum(E, s) orelse self.bad("[{s}] {s} must be {s}", .{ sec, key, choices });
    }

    /// A list of strings, each checked by `ok`; absent means empty.
    fn strings(self: Parser, t: *const toml.Table, sec: []const u8, key: []const u8, ok: *const fn ([]const u8) bool, msg: []const u8) ![]const []const u8 {
        const v = t.get(key) orelse return &.{};
        const arr = switch (v) {
            .array => |x| x,
            else => return self.bad("[{s}] {s} must be a list of strings, not {s}", .{ sec, key, v.typeName() }),
        };
        const out = try self.arena.alloc([]const u8, arr.items.items.len);
        for (arr.items.items, out) |item, *dst| {
            const s = switch (item) {
                .string => |x| x,
                else => return self.bad("[{s}] {s} entries must be strings, not {s}", .{ sec, key, item.typeName() }),
            };
            if (!ok(s)) return self.bad("[{s}] {s}: {s}: '{s}'", .{ sec, key, msg, s });
            dst.* = try self.arena.dupe(u8, s);
        }
        return out;
    }
};

fn fail(diag: *Diag, msg: []const u8) error{BadAnswers} {
    diag.message = msg;
    return error.BadAnswers;
}

test "extra mounts and the firmware choice in an answers file" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var diag: Diag = .{};
    const system = "[system]\nroot_hash = \"$6$saltsalt$rootrootrootroot\"\nuser = \"u\"\nuser_hash = \"$6$saltsalt$useruseruseruser\"\n";
    const head = "[install]\ndisk = \"sda\"\npartitioning = \"existing\"\nfirmware = \"bios\"\n" ++ system ++ "[partitions]\nroot = \"sda2\"\nroot_options = \"noatime\"\n";
    const a = try parse(arena, head ++ "[[partitions.mount]]\ndevice = \"sdb1\"\nat = \"/home\"\n[[partitions.mount]]\ndevice = \"sdb2\"\nat = \"/var\"\nformat = true\nfs = \"btrfs\"\noptions = \"noatime\"\n", &diag);
    try std.testing.expectEqual(FirmwareChoice.bios, a.firmware);
    try std.testing.expectEqualStrings("noatime", a.root_options.?);
    try std.testing.expectEqual(@as(usize, 2), a.mounts.len);
    try std.testing.expect(!a.mounts[0].format and a.mounts[1].format and a.mounts[1].fs == .btrfs);
    // Swap: at = "swap", kept or made with mkswap; any number of them.
    const sw = try parse(arena, head ++ "[[partitions.mount]]\ndevice = \"sda3\"\nat = \"swap\"\nformat = true\n[[partitions.mount]]\ndevice = \"sdb3\"\nat = \"swap\"\n", &diag);
    try std.testing.expectEqual(@as(usize, 2), sw.mounts.len);
    try std.testing.expect(std.mem.eql(u8, sw.mounts[0].at, "swap") and sw.mounts[0].format and !sw.mounts[1].format);
    for ([_][]const u8{
        "[[partitions.mount]]\ndevice = \"sda3\"\nat = \"swap\"\nformat = true\nfs = \"ext4\"\n",
        "[[partitions.mount]]\ndevice = \"sda3\"\nat = \"SWAP\"\n",
        "[[partitions.mount]]\ndevice = \"sdb1\"\n",
        "[[partitions.mount]]\ndevice = \"sdb1\"\nat = \"/etc\"\n",
        "[[partitions.mount]]\ndevice = \"sdb1\"\nat = \"/a\"\nfs = \"ext4\"\n",
        "[[partitions.mount]]\ndevice = \"sdb1\"\nat = \"/a\"\noptions = \"a b\"\n",
    }) |bad| try std.testing.expectError(error.BadAnswers, parse(arena, try std.mem.concat(arena, u8, &.{ head, bad }), &diag));
    // Only for manual partitioning.
    try std.testing.expectError(error.BadAnswers, parse(arena, "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\n" ++ system ++ "[partitions]\nroot_options = \"noatime\"\n", &diag));
}

test "validators" {
    try std.testing.expect(validHostname("dkrescue"));
    try std.testing.expect(validHostname("a-b.example"));
    try std.testing.expect(!validHostname("-a"));
    try std.testing.expect(!validHostname("a_b"));
    try std.testing.expect(!validHostname(""));
    try std.testing.expect(validUsername("dakota"));
    try std.testing.expect(validUsername("_x-1$"));
    try std.testing.expect(!validUsername("Dakota"));
    try std.testing.expect(!validUsername("1abc"));
    try std.testing.expect(validHash("$6$salt$abcdef"));
    try std.testing.expect(!validHash("hunter2"));
    try std.testing.expect(validHash("$y$j9T$F5Jx5fExrKuHp53xLKQ..1$tnSYvahCwPBHKZUspmcxMfb0.WiB9W.zEaKlOBL35rC"));
    try std.testing.expect(validHash("$6$rounds=5000$salt$abc/def."));
    try std.testing.expect(validHash("$argon2id$v=19$m=65536,t=3,p=4$c2FsdA$aGFzaA+/"));
    for ([_][]const u8{ "$6$salt$ab\nroot2:x", "$6$salt$ab:cd", "$6$salt$ab cd", "$6$salt$" }) |bad| try std.testing.expect(!validHash(bad));
    try std.testing.expect(validTimezone("Europe/Berlin"));
    try std.testing.expect(!validTimezone("../etc/passwd"));
}

test "parse: user_admin and [[users]]" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const head =
        \\[install]
        \\disk = "sda"
        \\partitioning = "auto"
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
        \\
    ;
    var a = try parse(arena, head, &diag);
    try std.testing.expect(a.user_admin);
    try std.testing.expectEqual(@as(usize, 0), a.extra_users.len);
    a = try parse(arena, head ++
        \\user_admin = false
        \\[[users]]
        \\name = "bob"
        \\hash = "$6$salt$bobhash"
        \\[[users]]
        \\name = "carol"
        \\hash = "$6$salt$carolhash"
        \\admin = true
    , &diag);
    try std.testing.expect(!a.user_admin);
    try std.testing.expectEqual(@as(usize, 2), a.extra_users.len);
    try std.testing.expect(!a.extra_users[0].admin);
    try std.testing.expect(a.extra_users[1].admin);
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "[[users]]\nname = \"dakota\"\nhash = \"$6$salt$h\"\n", &diag));
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "[[users]]\nname = \"bob\"\n", &diag));
}

test "parse a full answers file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const a = try parse(arena_state.allocator(),
        \\[install]
        \\disk = "sda"
        \\partitioning = "existing"
        \\[partitions]
        \\root = "sda3"
        \\esp = "sda2"
        \\format_esp = true
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
        \\timezone = "Europe/Berlin"
    , &diag);
    try std.testing.expectEqualStrings("sda", a.disk);
    try std.testing.expectEqual(Partitioning.existing, a.partitioning);
    try std.testing.expect(a.format_esp);
    try std.testing.expectEqualStrings("dkrescue", a.hostname);
    try std.testing.expectEqualStrings("Europe/Berlin", a.timezone);
}

test "root_fs: default ext4; a name from the list; anything else is an error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tail =
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
    ;
    var diag: Diag = .{};
    const d = try parse(arena, "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\n" ++ tail, &diag);
    try std.testing.expectEqual(fs_mod.Fs.ext4, d.root_fs);
    const b = try parse(arena, "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\nroot_fs = \"btrfs\"\n" ++ tail, &diag);
    try std.testing.expectEqual(fs_mod.Fs.btrfs, b.root_fs);
    try std.testing.expectError(error.BadAnswers, parse(arena, "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\nroot_fs = \"ntfs\"\n" ++ tail, &diag));
}

test "parse the packages section" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const base =
        \\[install]
        \\disk = "sda"
        \\partitioning = "auto"
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
        \\[packages]
        \\install = ["nano", "htop", "git"]
        \\keep_repo = true
    ;
    const a = try parse(arena_state.allocator(), base, &diag);
    try std.testing.expectEqual(@as(usize, 3), a.packages.len);
    try std.testing.expectEqualStrings("htop", a.packages[1]);
    try std.testing.expect(a.keep_repo and !a.upgrade and !a.online);
    const online = try std.mem.concat(arena_state.allocator(), u8, &.{ base, "\nupgrade = true\nonline = true\n" });
    const o = try parse(arena_state.allocator(), online, &diag);
    try std.testing.expect(o.upgrade and o.online);
    // Well-formed TOML with a name apk would read as an option.
    const bad = try std.mem.replaceOwned(u8, arena_state.allocator(), base, "\"htop\"", "\"--root=/\"");
    try std.testing.expectError(error.BadAnswers, parse(arena_state.allocator(), bad, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message, "invalid package name") != null);
    try std.testing.expect(!validPackageName("--root"));
    try std.testing.expect(validPackageName("libstdc++"));
}

test "parse services, ssh and the optional system keys" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const a = try parse(arena_state.allocator(),
        \\[install]
        \\disk = "sda"
        \\partitioning = "auto"
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
        \\ntp = false
        \\firewall = true
        \\selinux = "enforcing"
        \\[services]
        \\enable = ["cupsd"]
        \\disable = ["avahi-daemon", "bluetoothd"]
        \\[ssh]
        \\enable = true
        \\root_login = "prohibit-password"
        \\password_auth = false
        \\authorized_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@host"
    , &diag);
    try std.testing.expectEqual(false, a.ntp.?);
    try std.testing.expectEqual(SelinuxMode.enforcing, a.selinux.?);
    try std.testing.expectEqual(@as(usize, 2), a.services_disable.len);
    try std.testing.expectEqual(RootLogin.@"prohibit-password", a.ssh.?.root_login);
    try std.testing.expect(!a.ssh.?.password_auth);
    // The old single-key field is still read.
    try std.testing.expectEqual(@as(usize, 1), a.ssh.?.authorized_keys.len);
    try std.testing.expect(!validPubKey("ssh-rsa"));
    try std.testing.expect(!validPubKey("hello world AAAAAAAAAAAAAAAAAAAA"));
}

test "several authorized keys: list, old single field, duplicates" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    var diag: Diag = .{};
    const head = "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\n[system]\nroot_hash = \"$6$salt$roothash\"\nuser = \"u\"\nuser_hash = \"$6$salt$userhash\"\n[ssh]\n";
    const k1 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl one@host";
    const k2 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB2bU3v9w8Yk7mN0pQ1rS2tU3vW4xY5zA6bC7dE8fG9h two@host";
    // The list, and the same key as k1 with another comment in the old field: it counts once.
    const a = try parse(arena, head ++ "authorized_key = \"" ++ k1 ++ "\"\nauthorized_keys = [\"" ++ k2 ++ "\", \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl again\"]\n", &diag);
    const keys = a.ssh.?.authorized_keys;
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    try std.testing.expectEqualStrings(k1, keys[0]);
    try std.testing.expectEqualStrings(k2, keys[1]);
    // The old field alone.
    const old = try parse(arena, head ++ "authorized_key = \"" ++ k2 ++ "\"\n", &diag);
    try std.testing.expectEqualStrings(k2, old.ssh.?.authorized_keys[0]);
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "authorized_keys = [\"ssh-ed25519 short\"]\n", &diag));
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "authorized_keys = \"" ++ k1 ++ "\"\n", &diag));
    // A backup folder for a generated key: only with generate_key, and an absolute path.
    const g = try parse(arena, head ++ "generate_key = true\nkey_backup = \"/run/live/host/sdb1/keys\"\n", &diag);
    try std.testing.expectEqualStrings("/run/live/host/sdb1/keys", g.ssh.?.key_backup.?);
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "key_backup = \"/run/live/host/sdb1\"\n", &diag));
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "generate_key = true\nkey_backup = \"keys\"\n", &diag));
    try std.testing.expectError(error.BadAnswers, parse(arena, head ++ "generate_key = true\nkey_backup = \"/media/../etc\"\n", &diag));
}

test "key lines in a key file, and what makes two keys the same" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const arena = st.allocator();
    const text =
        \\# my keys
        \\ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl laptop
        \\
        \\from="10.0.0.1" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB2bU3v9w8Yk7mN0pQ1rS2tU3vW4xY5zA6bC7dE8fG9h restricted
        \\  ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 desktop  
        \\ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl laptop again
        \\not a key
    ;
    const lines = try pubKeyLines(arena, text);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 desktop", lines[1]);
    try std.testing.expect(sameKey(lines[0], lines[2]) and !sameKey(lines[0], lines[1]));
    var list: std.ArrayList([]const u8) = .empty;
    for (lines) |l| _ = try addKey(arena, &list, l);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expect(sameKey("ssh-rsa  AAAAB3NzaC1yc2EAAAADAQABAAABAQC7", lines[1]));
    try std.testing.expect(!sameKey("ssh-rsa", "ssh-rsa"));
}

test "network validators and section" {
    try std.testing.expect(validCidr("192.168.1.5/24"));
    try std.testing.expect(!validCidr("192.168.1.5"));
    try std.testing.expect(!validCidr("300.1.1.1/24"));
    try std.testing.expect(validCidr("2001:db8::5/64"));
    try std.testing.expect(!validCidr("2001:db8::5::1/64"));
    try std.testing.expect(validIp("::1") and validIp("9.9.9.9") and !validIp("host"));
    try std.testing.expect(validPsk("password1") and !validPsk("short") and !validSsid("a\"b"));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const a = try parse(arena_state.allocator(),
        \\[install]
        \\disk = "sda"
        \\partitioning = "auto"
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
        \\domain = "example.org"
        \\[network]
        \\dns = ["1.1.1.1", "9.9.9.9"]
        \\wifi_ssid = "Home"
        \\wifi_psk = "hunter2hunter2"
        \\
        \\[[network.iface]]
        \\name = "eth0"
        \\kind = "static"
        \\address = "192.168.1.5/24"
        \\gateway = "192.168.1.1"
        \\
        \\[[network.iface]]
        \\name = "eth1"
        \\kind = "disabled"
        \\
    , &diag);
    try std.testing.expectEqual(@as(usize, 2), a.network.?.ifaces.len);
    try std.testing.expectEqual(IfaceKind.static, a.network.?.ifaces[0].kind);
    try std.testing.expectEqualStrings("Home", a.network.?.wifi.?.ssid);
    try std.testing.expectEqualStrings("example.org", a.domain.?);
}

test "autoinstall keys and post commands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const a = try parse(arena_state.allocator(),
        \\[install]
        \\disk = "largest"
        \\partitioning = "auto"
        \\confirm_erase = "/dev/disk/by-id/nvme-X"
        \\when_done = "poweroff"
        \\[system]
        \\root_hash = "$6$salt$roothash"
        \\user = "dakota"
        \\user_hash = "$6$salt$userhash"
        \\[post]
        \\commands = ["echo one > /etc/one", "echo two > /etc/two"]
    , &diag);
    try std.testing.expectEqualStrings("largest", a.disk);
    try std.testing.expectEqualStrings("/dev/disk/by-id/nvme-X", a.confirm_erase.?);
    try std.testing.expectEqual(WhenDone.poweroff, a.when_done);
    try std.testing.expectEqual(@as(usize, 2), a.post.len);
    try std.testing.expectError(error.BadAnswers, parse(arena_state.allocator(), "[install]\ndisk = \"sda\"\npartitioning = \"auto\"\nwhen_done = \"explode\"\n", &diag));
    try std.testing.expectEqualStrings("[install] when_done must be reboot, poweroff or shell", diag.message);
}

test "parse rejects plain-text passwords and names the key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.BadAnswers, parse(arena_state.allocator(),
        \\[install]
        \\disk = "sda"
        \\partitioning = "auto"
        \\[system]
        \\root_hash = "hunter2"
    , &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message, "root_hash") != null);
    // A syntax error carries the line; a wrong value names the section and key instead.
    try std.testing.expectError(error.BadAnswers, parse(arena_state.allocator(), "[install]\ndisk = \n", &diag));
    try std.testing.expectEqual(@as(usize, 2), diag.line);
}
