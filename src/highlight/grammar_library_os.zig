//! What the GrammarLibrary loader needs from the OS. The executable passes `native()`.
//! Tests pass a counting wrapper of it.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const OpenError = error{ OpenFailed, MemoryDenied, OutOfMemory };

/// Owned by the loader task. An open copies the `dlerror` text or the errno name into it,
/// because the `dlerror` buffer is static and the next `dlopen` overwrites it.
pub const Diagnostic = struct {
    text: std.ArrayList(u8),

    pub fn init(buffer: []u8) Diagnostic {
        return .{ .text = .initBuffer(buffer) };
    }

    /// Keeps as much of `bytes` as the buffer holds.
    pub fn set(self: *Diagnostic, bytes: []const u8) void {
        self.text.clearRetainingCapacity();
        self.text.appendSliceBounded(bytes[0..@min(bytes.len, self.text.capacity)]) catch |err| switch (err) {
            error.OutOfMemory => unreachable,
        };
    }

    /// The C name of the errno, such as `EACCES`.
    pub fn setErrno(self: *Diagnostic, errno: linux.E) void {
        var buffer: [32]u8 = undefined;
        self.set(std.fmt.bufPrint(&buffer, "E{t}", .{errno}) catch |err| switch (err) {
            error.NoSpaceLeft => unreachable,
        });
    }
};

pub const LoaderOs = struct {
    ctx: *anyopaque,
    /// The effective user ID for the owner check of the temp store. `native` reads `geteuid`.
    euid: std.posix.uid_t,
    /// `dlopen` of a checked file.
    openFile: *const fn (ctx: *anyopaque, path: [:0]const u8, diag: *Diagnostic) OpenError!*anyopaque,
    /// A Memory load of checked bytes. Null where the OS has none.
    openMemory: ?*const fn (ctx: *anyopaque, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque,
    /// `dlsym` on a handle from `openFile` or `openMemory`.
    lookup: *const fn (ctx: *anyopaque, handle: *anyopaque, symbol: [:0]const u8) ?*const anyopaque,
    /// True when the file system of the folder forbids executable mappings.
    forbidsExec: *const fn (ctx: *anyopaque, dir_path: [:0]const u8) bool,
    /// The real clock, for the touch before an open and for the age rule.
    now: *const fn (ctx: *anyopaque, io: std.Io) std.Io.Timestamp,
};

const native_ctx: u8 = 0;

pub fn native() LoaderOs {
    return .{
        .ctx = @constCast(&native_ctx),
        .euid = std.c.geteuid(),
        .openFile = nativeOpenFile,
        .openMemory = if (builtin.os.tag == .linux) nativeOpenMemory else null,
        .lookup = nativeLookup,
        .forbidsExec = nativeForbidsExec,
        .now = nativeNow,
    };
}

const rtld: std.c.RTLD = if (@hasField(std.c.RTLD, "LOCAL")) .{ .NOW = true, .LOCAL = true } else .{ .NOW = true };

fn nativeOpenFile(ctx: *anyopaque, path: [:0]const u8, diag: *Diagnostic) OpenError!*anyopaque {
    _ = ctx;
    return std.c.dlopen(path, rtld) orelse {
        diag.set(if (std.c.dlerror()) |text| std.mem.span(text) else "dlopen failed");
        return error.OpenFailed;
    };
}

fn nativeLookup(ctx: *anyopaque, handle: *anyopaque, symbol: [:0]const u8) ?*const anyopaque {
    _ = ctx;
    return std.c.dlsym(handle, symbol);
}

fn nativeOpenMemory(ctx: *anyopaque, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque {
    _ = ctx;
    return openMemoryWith(linux.memfd_create, name, bytes, diag);
}

fn nativeNow(ctx: *anyopaque, io: std.Io) std.Io.Timestamp {
    _ = ctx;
    return std.Io.Clock.real.now(io);
}

/// Asks the nearest existing folder of `dir_path`. Any error other than a missing folder
/// returns false, so the open reports the real failure.
fn nativeForbidsExec(ctx: *anyopaque, dir_path: [:0]const u8) bool {
    _ = ctx;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var path: []const u8 = dir_path;
    while (true) {
        const terminated = std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0) catch |err| switch (err) {
            error.NoSpaceLeft => return false,
        };
        return mountForbidsExec(terminated) orelse {
            path = std.fs.path.dirname(path) orelse return false;
            continue;
        };
    }
}

/// Null when the path does not exist.
fn mountForbidsExec(path: [:0]const u8) ?bool {
    switch (builtin.os.tag) {
        .linux => {
            var buffer: statvfs_h.struct_statvfs = undefined;
            const rc = statvfs_h.statvfs(path, &buffer);
            if (rc == 0) return buffer.f_flag & statvfs_h.ST_NOEXEC != 0;
            return if (std.c.errno(rc) == .NOENT) null else false;
        },
        .macos => {
            var buffer: DarwinStatfs = undefined;
            const rc = darwin_statfs(path, &buffer);
            if (rc == 0) return buffer.flags & darwin_mnt_noexec != 0;
            return if (std.c.errno(rc) == .NOENT) null else false;
        },
        else => return false,
    }
}

const statvfs_h = if (builtin.os.tag == .linux) @cImport({
    // ST_NOEXEC is a GNU extension of sys/statvfs.h.
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("sys/statvfs.h");
}) else struct {};

/// `struct statfs` of `sys/mount.h` with 64-bit inodes, the only layout on arm64.
const DarwinStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};

const darwin_mnt_noexec = 0x00000004;

/// x86_64 keeps `statfs` for the old layout, and `statfs$INODE64` takes this one.
const darwin_statfs = @extern(*const fn (path: [*:0]const u8, buffer: *DarwinStatfs) callconv(.c) c_int, .{
    .name = if (builtin.cpu.arch == .x86_64) "statfs$INODE64" else "statfs",
});

/// `memfd_create` as the raw Linux syscall, so a test can return each errno.
pub const MemfdCreate = *const fn (name: [*:0]const u8, flags: u32) usize;

/// include/uapi/linux/memfd.h, Linux 6.3. Zig 0.16 std has no constant for it.
pub const MFD_EXEC = 0x0010;

/// Retries without `MFD_EXEC` only after `EINVAL`. A retry after `EACCES` would go around
/// `vm.memfd_noexec=2`, because the kernel then adds `MFD_NOEXEC_SEAL` and `dlopen` still maps the code.
pub fn createMemfd(memfd_create: MemfdCreate, name: [:0]const u8, diag: *Diagnostic) OpenError!linux.fd_t {
    var flags: u32 = linux.MFD.CLOEXEC | MFD_EXEC;
    while (true) {
        const rc = memfd_create(name, flags);
        const errno = linux.errno(rc);
        switch (errno) {
            .SUCCESS => return @intCast(rc),
            // A kernel older than 6.3 does not know MFD_EXEC, and there every memfd allows execution.
            .INVAL => if (flags != linux.MFD.CLOEXEC) {
                flags = linux.MFD.CLOEXEC;
                continue;
            },
            .NOMEM => {
                diag.setErrno(errno);
                return error.OutOfMemory;
            },
            else => {},
        }
        diag.setErrno(errno);
        return error.MemoryDenied;
    }
}

/// The Linux Memory load: a memfd from `memfd_create`, all bytes written, and `dlopen` of
/// `/proc/self/fd/<fd>`. A loaded memfd stays open until the process ends, because a later
/// memfd with the same number would make `dlopen` return the first library.
pub fn openMemoryWith(memfd_create: MemfdCreate, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque {
    const fd = try createMemfd(memfd_create, name, diag);
    errdefer _ = linux.close(fd);
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        const errno = linux.errno(rc);
        switch (errno) {
            .SUCCESS => written += rc,
            .INTR => {},
            .NOMEM, .NOSPC => {
                diag.setErrno(errno);
                return error.OutOfMemory;
            },
            else => {
                diag.setErrno(errno);
                return error.OpenFailed;
            },
        }
    }
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/self/fd/{d}", .{fd}, 0) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable,
    };
    return nativeOpenFile(@constCast(&native_ctx), path, diag);
}

/// The owner and the mode of an open file or folder.
pub const Owner = struct { uid: std.posix.uid_t, mode: u32 };

pub fn owner(fd: std.posix.fd_t) error{StatFailed}!Owner {
    switch (builtin.os.tag) {
        .linux => {
            var buffer: linux.Statx = undefined;
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true }, &buffer);
            if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
            return .{ .uid = buffer.uid, .mode = buffer.mode };
        },
        else => {
            var buffer: std.c.Stat = undefined;
            if (std.c.fstat(fd, &buffer) != 0) return error.StatFailed;
            return .{ .uid = buffer.uid, .mode = buffer.mode };
        },
    }
}

/// `owner` of a path without following a symlink. Needs no read permission on the path.
pub fn pathOwner(path: [:0]const u8) error{StatFailed}!Owner {
    switch (builtin.os.tag) {
        .linux => {
            var buffer: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &buffer);
            if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
            return .{ .uid = buffer.uid, .mode = buffer.mode };
        },
        else => {
            var buffer: std.c.Stat = undefined;
            if (std.c.fstatat(std.c.AT.FDCWD, path, &buffer, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.StatFailed;
            return .{ .uid = buffer.uid, .mode = buffer.mode };
        },
    }
}

const testing = std.testing;

fn errnoResult(e: linux.E) usize {
    return @bitCast(-@as(isize, @intFromEnum(e)));
}

/// A `memfd_create` that returns the scripted results in order and records each flags value.
const ScriptedMemfd = struct {
    var results: [2]usize = undefined;
    var flags: [2]u32 = undefined;
    var calls: usize = 0;

    fn script(first: usize, second: usize) void {
        results = .{ first, second };
        calls = 0;
    }

    fn create(name: [*:0]const u8, value: u32) usize {
        _ = name;
        flags[calls] = value;
        calls += 1;
        return results[calls - 1];
    }
};

test "M33 loader memfd_create gets MFD_EXEC and retries once with MFD_CLOEXEC only after EINVAL" {
    var buffer: [64]u8 = undefined;
    var diag: Diagnostic = .init(&buffer);
    ScriptedMemfd.script(errnoResult(.INVAL), 7);
    try testing.expectEqual(7, try createMemfd(ScriptedMemfd.create, "bbr-grammar-sql", &diag));
    try testing.expectEqual(2, ScriptedMemfd.calls);
    try testing.expectEqual(linux.MFD.CLOEXEC | MFD_EXEC, ScriptedMemfd.flags[0]);
    try testing.expectEqual(linux.MFD.CLOEXEC, ScriptedMemfd.flags[1]);

    ScriptedMemfd.script(errnoResult(.INVAL), errnoResult(.INVAL));
    try testing.expectError(error.MemoryDenied, createMemfd(ScriptedMemfd.create, "bbr-grammar-sql", &diag));
    try testing.expectEqual(2, ScriptedMemfd.calls);
}

test "M33 loader memfd_create denials never retry and keep the errno name" {
    var buffer: [64]u8 = undefined;
    var diag: Diagnostic = .init(&buffer);
    inline for ([_]linux.E{ .ACCES, .PERM, .NOSYS, .MFILE, .NFILE }) |e| {
        ScriptedMemfd.script(errnoResult(e), 7);
        try testing.expectError(error.MemoryDenied, createMemfd(ScriptedMemfd.create, "bbr-grammar-sql", &diag));
        try testing.expectEqual(1, ScriptedMemfd.calls);
        try testing.expectEqualStrings("E" ++ @tagName(e), diag.text.items);
    }
    ScriptedMemfd.script(errnoResult(.NOMEM), 7);
    try testing.expectError(error.OutOfMemory, createMemfd(ScriptedMemfd.create, "bbr-grammar-sql", &diag));
    try testing.expectEqual(1, ScriptedMemfd.calls);
}

test "M33 loader the native openFile keeps the dlerror text of a failed dlopen" {
    var buffer: [512]u8 = undefined;
    var diag: Diagnostic = .init(&buffer);
    const loader_os = native();
    try testing.expectError(error.OpenFailed, loader_os.openFile(loader_os.ctx, "/nonexistent/bbr-grammar-missing.so", &diag));
    try testing.expect(diag.text.items.len != 0);
}

test "M33 loader the native forbidsExec on Linux follows the noexec option of /proc" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // procfs reports size 0, so the read streams.
    const file = try std.Io.Dir.cwd().openFile(testing.io, "/proc/self/mounts", .{});
    defer file.close(testing.io);
    var reader = file.readerStreaming(testing.io, &.{});
    const mounts = try reader.interface.allocRemaining(testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(mounts);
    var proc_noexec: ?bool = null;
    var lines = std.mem.splitScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        const mount_point = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const options = fields.next() orelse continue;
        if (!std.mem.eql(u8, mount_point, "/proc")) continue;
        var flags = std.mem.splitScalar(u8, options, ',');
        proc_noexec = while (flags.next()) |flag| {
            if (std.mem.eql(u8, flag, "noexec")) break true;
        } else false;
    }
    const loader_os = native();
    try testing.expectEqual(proc_noexec orelse return error.SkipZigTest, loader_os.forbidsExec(loader_os.ctx, "/proc"));
    try expectTempFolderAllowsExec();
}

test "M33 loader the native LoaderOs on macOS has no Memory load and reads MNT_NOEXEC" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const loader_os = native();
    try testing.expectEqual(null, loader_os.openMemory);
    try expectTempFolderAllowsExec();
    const vm = "/System/Volumes/VM";
    _ = std.Io.Dir.cwd().statFile(testing.io, vm, .{}) catch return;
    try testing.expect(loader_os.forbidsExec(loader_os.ctx, vm));
    try testing.expect(loader_os.forbidsExec(loader_os.ctx, vm ++ "/bbr-missing/child"));
}

fn expectTempFolderAllowsExec() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    const missing = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/missing/child", .{folder}, 0);
    defer testing.allocator.free(missing);
    const loader_os = native();
    try testing.expect(!loader_os.forbidsExec(loader_os.ctx, folder));
    try testing.expect(!loader_os.forbidsExec(loader_os.ctx, missing));
}

test "M33 loader owner reads the user and the mode of an open folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "private", .fromMode(0o700));
    var dir = try tmp.dir.openDir(testing.io, "private", .{ .iterate = true });
    defer dir.close(testing.io);
    const found = try owner(dir.handle);
    try testing.expectEqual(std.c.geteuid(), found.uid);
    try testing.expectEqual(0o700, found.mode & 0o7777);
}
