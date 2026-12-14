const std = @import("std");
const builtin = @import("builtin");
const bbr = @import("bbr");
const diagnostics = bbr.diagnostics;
const BuiltInGrammar = @import("grammar_match.zig").BuiltInGrammar;
const Sha256 = std.crypto.hash.sha2.Sha256;
const c = @import("query_predicates.zig").c;
const os = @import("grammar_library_os.zig");
const libraries_mod = @import("grammar_libraries.zig");
const GrammarLibraries = libraries_mod.GrammarLibraries;
const LoaderOs = libraries_mod.LoaderOs;
const OpenError = libraries_mod.OpenError;
const Diagnostic = libraries_mod.Diagnostic;
const native = libraries_mod.native;
const Table = libraries_mod.Table;
const LibraryState = libraries_mod.LibraryState;
const Failure = libraries_mod.Failure;
const FailureStep = libraries_mod.FailureStep;
const Detail = libraries_mod.Detail;
const Outcome = libraries_mod.Outcome;
const Listener = libraries_mod.Listener;
const FileState = libraries_mod.FileState;
const StoreStatus = libraries_mod.StoreStatus;
const TempStoreStatus = libraries_mod.TempStoreStatus;
const StoreFile = libraries_mod.StoreFile;
const BuildId = libraries_mod.BuildId;

const testing = std.testing;
const fixture_options = @import("grammar_library_fixture");
const xz_stored_stream = @import("xz_stored_stream.zig");

test {
    _ = @import("grammar_library_os.zig");
}

const test_target = "test-target";
const user_folder = "bbr-grammar-libraries-{d}";

test "M33 an unavailable host GrammarLibrary returns no Spans and awaits its Grammar" {
    const harness = try Harness.create(.{ .package = false, .store = false, .memory = .none });
    defer harness.destroy();
    try testing.expect(try harness.libraries.waitBounded(.javascript) == .failed);
    var highlighter = @import("tree_sitter_highlighter.zig").TreeSitterHighlighter.init(testing.allocator, testing.io, null, &harness.libraries, .{});
    defer highlighter.deinit();

    const result = try highlighter.highlighter().highlight(testing.allocator, "main.js", "const answer = 1;\n");
    defer testing.allocator.free(result.spans);
    try testing.expectEqual(@as(usize, 0), result.spans.len);
    try testing.expectEqual(@as(usize, 1), result.awaiting.count());
    try testing.expect(result.awaiting.isSet(@intFromEnum(BuiltInGrammar.javascript)));
}

test "M33 Markdown keeps host Spans while its fence GrammarLibrary is unavailable" {
    const harness = try Harness.create(.{ .package = false, .store = false, .memory = .none });
    defer harness.destroy();
    try testing.expect(try harness.libraries.waitBounded(.javascript) == .failed);
    var highlighter = @import("tree_sitter_highlighter.zig").TreeSitterHighlighter.init(testing.allocator, testing.io, null, null, .{});
    defer highlighter.deinit();
    const warmup = try highlighter.highlighter().highlight(testing.allocator, "README.md", "# Title\n");
    testing.allocator.free(warmup.spans);
    highlighter.packages.libraries = &harness.libraries;

    const result = try highlighter.highlighter().highlight(testing.allocator, "README.md", "# Title\n\n```js\nconst answer = 1;\n```\n");
    defer testing.allocator.free(result.spans);
    var heading = false;
    var fence = false;
    for (result.spans) |span| {
        if (span.line == 1 and span.start == 0 and span.end == 7 and span.capture.role == .keyword) heading = true;
        if (span.line == 4 and span.start == 0 and span.end == 17 and span.capture.role == .string) fence = true;
    }
    try testing.expect(heading);
    try testing.expect(fence);
    try testing.expectEqual(@as(usize, 1), result.awaiting.count());
    try testing.expect(result.awaiting.isSet(@intFromEnum(BuiltInGrammar.javascript)));
}

test "M33 JavaScript highlights from the fixture GrammarLibrary after wait" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    try testing.expect(try harness.libraries.waitBounded(.javascript) == .ready);
    var highlighter = @import("tree_sitter_highlighter.zig").TreeSitterHighlighter.init(testing.allocator, testing.io, null, &harness.libraries, .{});
    defer highlighter.deinit();

    const result = try highlighter.highlighter().highlight(testing.allocator, "main.js", "const answer = 1;\n");
    defer testing.allocator.free(result.spans);
    var keyword = false;
    var number = false;
    for (result.spans) |span| {
        if (span.line == 1 and span.start == 0 and span.end == 5 and span.capture.role == .keyword) keyword = true;
        if (span.line == 1 and span.start == 15 and span.end == 16 and span.capture.role == .constant) number = true;
    }
    try testing.expect(keyword);
    try testing.expect(number);
    try testing.expectEqual(@as(usize, 0), result.awaiting.count());
    try testing.expectEqual(@as(usize, 1), harness.counting.files.items.len);
}

/// For the callbacks of the counting `LoaderOs`, whose signatures cannot return a test error.
fn panicOn(err: anyerror) noreturn {
    std.debug.panic("test fixture failed: {s}", .{@errorName(err)});
}
const library_extension = if (builtin.os.tag == .macos) "dylib" else "so";

fn testSha256(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

/// The fixture table: `javascript` is the fixture GrammarLibrary, `typescript` has its bytes
/// but no `tree_sitter_typescript`, and `css` has a pin that its stream does not match.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    library: []u8,
    table: Table,

    fn init() !Fixture {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const library = try std.Io.Dir.cwd().readFileAlloc(testing.io, fixture_options.library, a, .limited(64 << 20));
        const stream = try xz_stored_stream.write(a, library);
        const pin = testSha256(library);
        var wrong_pin = pin;
        wrong_pin[31] ^= 1;
        var table: Table = undefined;
        for (std.meta.tags(BuiltInGrammar)) |grammar| table.set(grammar, .{ .name = @tagName(grammar), .file_name = "unused", .size = 0, .sha256 = @splat(0), .compressed = "" });
        for ([_]struct { BuiltInGrammar, [32]u8 }{ .{ .javascript, pin }, .{ .typescript, pin }, .{ .css, wrong_pin } }) |item| {
            const grammar, const sha256 = item;
            table.set(grammar, .{
                .name = @tagName(grammar),
                .file_name = try std.fmt.allocPrint(a, "bbr-grammar-{s}-{x}." ++ library_extension, .{ @tagName(grammar), sha256[0..8] }),
                .size = library.len,
                .sha256 = sha256,
                .compressed = stream,
            });
        }
        return .{ .arena = arena, .library = library, .table = table };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }

    fn pinned(self: *const Fixture) [32]u8 {
        return self.table.get(.javascript).sha256;
    }
};

/// A `LoaderOs` that wraps `native` and records each path and byte slice that reaches an open.
const Counting = struct {
    mutex: std.Io.Mutex = .init,
    euid: std.posix.uid_t,
    memory: Memory = .file,
    fail_file_opens: bool = false,
    memory_dir: []const u8,
    noexec: [2]?[]const u8 = .{ null, null },
    files: std.ArrayList(Opened) = .empty,
    memories: std.ArrayList(Opened) = .empty,
    exec_checks: std.ArrayList([]u8) = .empty,
    /// The time that `now` returns. Null reads the real clock.
    clock: ?std.Io.Timestamp = null,
    /// The first `rendezvous` calls of `now` wait until all of them arrived.
    rendezvous: usize = 0,
    arrived: std.atomic.Value(usize) = .init(0),
    /// The first check of a path with this prefix waits until the loader task is canceled.
    cancel_in_check: ?[]const u8 = null,
    check_waits: std.atomic.Value(bool) = .init(false),

    const Memory = enum { none, file, deny, out_of_memory, fail, memfd_eacces };
    /// `folder_time` is the modification time of the folder of the file when `openFile` ran.
    const Opened = struct { path: []u8, sha256: [32]u8, folder_time: std.Io.Timestamp = .{ .nanoseconds = 0 } };

    fn loaderOs(self: *Counting) LoaderOs {
        return .{
            .ctx = self,
            .euid = self.euid,
            .openFile = openFile,
            .openMemory = if (self.memory == .none) null else openMemory,
            .lookup = lookup,
            .forbidsExec = forbidsExec,
            .now = now,
        };
    }

    fn deinit(self: *Counting) void {
        for ([_]*std.ArrayList(Opened){ &self.files, &self.memories }) |list| {
            for (list.items) |opened| testing.allocator.free(opened.path);
            list.deinit(testing.allocator);
        }
        for (self.exec_checks.items) |path| testing.allocator.free(path);
        self.exec_checks.deinit(testing.allocator);
    }

    fn record(self: *Counting, list: *std.ArrayList(Opened), path: []const u8, bytes: []const u8, folder_time: std.Io.Timestamp) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        const owned = testing.allocator.dupe(u8, path) catch |err| panicOn(err);
        list.append(testing.allocator, .{ .path = owned, .sha256 = testSha256(bytes), .folder_time = folder_time }) catch |err| panicOn(err);
    }

    fn openFile(ctx: *anyopaque, path: [:0]const u8, diag: *Diagnostic) OpenError!*anyopaque {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const bytes = std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 30)) catch |err| switch (err) {
            // A deinit cancels a read that blocks, as on a FIFO.
            error.Canceled => {
                testing.io.recancel();
                diag.set("canceled");
                return error.OpenFailed;
            },
            else => panicOn(err),
        };
        defer testing.allocator.free(bytes);
        const stat = std.Io.Dir.cwd().statFile(testing.io, std.fs.path.dirname(path).?, .{}) catch |err| panicOn(err);
        self.record(&self.files, path, bytes, stat.mtime);
        if (self.fail_file_opens) {
            diag.set("injected openFile failure");
            return error.OpenFailed;
        }
        return native().openFile(native().ctx, path, diag);
    }

    fn openMemory(ctx: *anyopaque, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.record(&self.memories, name, bytes, .{ .nanoseconds = 0 });
        switch (self.memory) {
            .none => unreachable,
            .deny => {
                diag.set("EACCES");
                return error.MemoryDenied;
            },
            .out_of_memory => {
                diag.set("ENOMEM");
                return error.OutOfMemory;
            },
            .fail => {
                diag.set("injected openMemory failure");
                return error.OpenFailed;
            },
            .memfd_eacces => return os.openMemoryWith(EaccesMemfd.create, name, bytes, diag),
            .file => {
                self.mutex.lockUncancelable(testing.io);
                const count = self.memories.items.len;
                self.mutex.unlock(testing.io);
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{s}-{d}." ++ library_extension, .{ self.memory_dir, name, count }, 0) catch |err| panicOn(err);
                std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes }) catch |err| panicOn(err);
                return native().openFile(native().ctx, path, diag);
            },
        }
    }

    fn lookup(ctx: *anyopaque, handle: *anyopaque, symbol: [:0]const u8) ?*const anyopaque {
        _ = ctx;
        return native().lookup(native().ctx, handle, symbol);
    }

    fn forbidsExec(ctx: *anyopaque, dir_path: [:0]const u8) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.cancel_in_check) |prefix| if (std.mem.startsWith(u8, dir_path, prefix) and !self.check_waits.swap(true, .acq_rel)) {
            while (true) testing.io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                error.Canceled => break,
            };
            testing.io.recancel();
        };
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.exec_checks.append(testing.allocator, testing.allocator.dupe(u8, dir_path) catch |err| panicOn(err)) catch |err| panicOn(err);
        for (self.noexec) |prefix| if (prefix) |value| if (std.mem.startsWith(u8, dir_path, value)) return true;
        return false;
    }

    fn now(ctx: *anyopaque, io: std.Io) std.Io.Timestamp {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (self.arrived.fetchAdd(1, .acq_rel) < self.rendezvous) {
            for (0..10_000) |_| {
                if (self.arrived.load(.acquire) >= self.rendezvous) break;
                io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                    error.Canceled => {
                        io.recancel();
                        break;
                    },
                };
            } else std.debug.panic("only {d} of {d} calls of now arrived", .{ self.arrived.load(.acquire), self.rendezvous });
        }
        return self.clock orelse std.Io.Clock.real.now(io);
    }

    fn checksUnder(self: *Counting, prefix: []const u8) usize {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        var count: usize = 0;
        for (self.exec_checks.items) |path| count += @intFromBool(std.mem.startsWith(u8, path, prefix));
        return count;
    }
};

fn errnoResult(e: std.os.linux.E) usize {
    return @bitCast(-@as(isize, @intFromEnum(e)));
}

const EaccesMemfd = struct {
    var calls: std.atomic.Value(usize) = .init(0);

    fn create(name: [*:0]const u8, flags: u32) usize {
        _ = name;
        _ = flags;
        _ = calls.fetchAdd(1, .monotonic);
        return errnoResult(.ACCES);
    }
};

const Setup = struct {
    package: bool = true,
    store: bool = true,
    memory: Counting.Memory = .file,
    store_noexec: bool = false,
    temp_noexec: bool = true,
    fail_file_opens: bool = false,
    euid: ?std.posix.uid_t = null,
    /// An absolute temp root instead of `<tmp>/temp`.
    temp_root: ?[]const u8 = null,
    diagnostic: diagnostics.Handle = .{},
};

/// A tmp folder with `package/`, `cache/`, `temp/`, and `memory/`, the fixture table, and a counting `LoaderOs`.
const Harness = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    package: []const u8,
    store: []const u8,
    /// A folder in `/tmp` that holds the default temp root and the cache home.
    temp_base: []const u8,
    temp_root: []const u8,
    fixture: Fixture,
    build_id: BuildId,
    counting: Counting,
    libraries: GrammarLibraries,
    live: bool,

    fn create(setup: Setup) !*Harness {
        const self = try testing.allocator.create(Harness);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        self.package = try std.fs.path.join(a, &.{ self.root, "package" });
        self.temp_base = try makeTempBase(a);
        errdefer std.Io.Dir.cwd().deleteTree(testing.io, self.temp_base) catch |err| panicOn(err);
        self.store = try std.fs.path.join(a, &.{ self.temp_base, "home", "cache", "bbr", "grammar-libraries", test_target });
        self.temp_root = setup.temp_root orelse try std.fs.path.join(a, &.{ self.temp_base, "temp" });
        try std.Io.Dir.cwd().createDir(testing.io, try std.fs.path.join(a, &.{ self.temp_base, "temp" }), .default_dir);
        try self.tmp.dir.createDir(testing.io, "package", .default_dir);
        try self.tmp.dir.createDir(testing.io, "memory", .default_dir);
        self.fixture = try Fixture.init();
        errdefer self.fixture.deinit();
        self.build_id = libraries_mod.buildId(&self.fixture.table);
        self.counting = .{
            .euid = setup.euid orelse std.c.geteuid(),
            .memory = setup.memory,
            .fail_file_opens = setup.fail_file_opens,
            .memory_dir = try std.fs.path.join(a, &.{ self.root, "memory" }),
            .noexec = .{ if (setup.store_noexec) self.store else null, if (setup.temp_noexec) self.temp_root else null },
        };
        self.libraries = try .init(testing.allocator, testing.io, &self.fixture.table, self.counting.loaderOs(), .{
            .package = if (setup.package) self.package else null,
            .store = if (setup.store) self.store else null,
            .temp_root = self.temp_root,
            .target_name = test_target,
            .build_id = self.build_id,
        }, setup.diagnostic);
        self.live = true;
        return self;
    }

    fn deinitLibraries(self: *Harness) void {
        if (!self.live) return;
        self.libraries.deinit();
        self.live = false;
    }

    fn destroy(self: *Harness) void {
        self.deinitLibraries();
        self.counting.deinit();
        self.fixture.deinit();
        std.Io.Dir.cwd().deleteTree(testing.io, self.temp_base) catch |err| panicOn(err);
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn path(self: *Harness, parts: []const []const u8) []const u8 {
        return std.fs.path.join(self.arena.allocator(), parts) catch |err| panicOn(err);
    }

    /// `<store>/<build_id>`.
    fn storeBuild(self: *Harness) []const u8 {
        return self.path(&.{ self.store, &self.build_id });
    }

    fn storeFile(self: *Harness, grammar: BuiltInGrammar) []const u8 {
        return self.path(&.{ self.storeBuild(), self.fixture.table.get(grammar).file_name });
    }

    fn packageFile(self: *Harness, grammar: BuiltInGrammar) []const u8 {
        return self.path(&.{ self.package, self.fixture.table.get(grammar).file_name });
    }

    fn userFolder(self: *Harness) []const u8 {
        return self.libraries.tempStoreFolder();
    }

    /// `<temp root>/bbr-grammar-libraries-<euid>/<target_name>`.
    fn tempTarget(self: *Harness) []const u8 {
        return self.path(&.{ self.userFolder(), test_target });
    }

    fn tempBuild(self: *Harness) []const u8 {
        return self.path(&.{ self.tempTarget(), &self.build_id });
    }

    fn tempFile(self: *Harness, grammar: BuiltInGrammar) []const u8 {
        return self.path(&.{ self.tempBuild(), self.fixture.table.get(grammar).file_name });
    }

    /// One more process of the build `id` with the folders of the harness, which loads the
    /// fixture at the time `at` and ends.
    fn runBuild(self: *Harness, id: BuildId, at: std.Io.Timestamp) !void {
        var counting: Counting = .{ .euid = self.counting.euid, .memory = self.counting.memory, .memory_dir = self.counting.memory_dir, .noexec = self.counting.noexec, .clock = at };
        defer counting.deinit();
        var libraries: GrammarLibraries = try .init(testing.allocator, testing.io, &self.fixture.table, counting.loaderOs(), .{
            .package = null,
            .store = self.store,
            .temp_root = self.temp_root,
            .target_name = test_target,
            .build_id = id,
        }, .{});
        defer libraries.deinit();
        try expectReady(try libraries.waitBounded(.javascript));
    }

    /// The fixture library with one changed byte.
    fn damaged(self: *Harness) []const u8 {
        const bytes = self.arena.allocator().dupe(u8, self.fixture.library) catch |err| panicOn(err);
        bytes[bytes.len / 2] ^= 0xff;
        return bytes;
    }

    fn expectAllPinned(self: *Harness) !void {
        const pin = self.fixture.pinned();
        for (self.counting.files.items) |opened| try testing.expectEqualSlices(u8, &pin, &opened.sha256);
        for (self.counting.memories.items) |opened| try testing.expectEqualSlices(u8, &pin, &opened.sha256);
    }
};

/// A new folder in `/tmp`, by its real path. The temp store checks each folder above its temp
/// root, and a folder above the Zig cache can give write access to a group.
fn makeTempBase(gpa: std.mem.Allocator) ![:0]u8 {
    var random: [8]u8 = undefined;
    testing.io.random(&random);
    var buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "/tmp/bbr-grammar-test-{x}", .{&random});
    try std.Io.Dir.cwd().createDir(testing.io, path, .default_dir);
    errdefer std.Io.Dir.cwd().deleteTree(testing.io, path) catch |err| panicOn(err);
    return std.Io.Dir.cwd().realPathFileAlloc(testing.io, path, gpa);
}

/// Replaces the file with a rename. A write in place would change the pages of a loaded
/// GrammarLibrary, and glibc reads them in each later `dlopen`. New folders get mode 0700, as
/// the store folders need.
fn writePath(path: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| (try cwd.createDirPathOpen(testing.io, parent, .{ .permissions = .fromMode(0o700) })).close(testing.io);
    const next = try std.fmt.allocPrint(testing.allocator, "{s}.next", .{path});
    defer testing.allocator.free(next);
    try cwd.writeFile(testing.io, .{ .sub_path = next, .data = bytes });
    try cwd.rename(next, cwd, path, testing.io);
}

fn readPath(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 30));
}

fn exists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(testing.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => panicOn(err),
    };
    return true;
}

fn mode(path: []const u8) !std.posix.mode_t {
    const stat = try std.Io.Dir.cwd().statFile(testing.io, path, .{ .follow_symlinks = false });
    return stat.permissions.toMode() & 0o7777;
}

fn setMode(path: []const u8, value: std.posix.mode_t) !void {
    try std.Io.Dir.cwd().setFilePermissions(testing.io, path, .fromMode(value), .{ .follow_symlinks = false });
}

fn entryCount(path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(testing.io)) |_| count += 1;
    return count;
}

fn hasPartial(path: []const u8) !bool {
    var dir = std.Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    while (try iterator.next(testing.io)) |item| if (std.mem.startsWith(u8, item.name, ".partial-")) return true;
    return false;
}

/// The time of `Counting.clock` in the tests that set it.
const clock_start: std.Io.Timestamp = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s };

fn ago(age: std.Io.Duration) std.Io.Timestamp {
    return .{ .nanoseconds = clock_start.nanoseconds - age.nanoseconds };
}

/// Gives the file the modification time `age` before `clock_start`.
fn setAge(path: []const u8, age: std.Io.Duration) !void {
    try std.Io.Dir.cwd().setTimestamps(testing.io, path, .{
        .follow_symlinks = false,
        .modify_timestamp = .{ .new = ago(age) },
    });
}

fn mtimeOf(path: []const u8) !std.Io.Timestamp {
    return (try std.Io.Dir.cwd().statFile(testing.io, path, .{ .follow_symlinks = false })).mtime;
}

fn expectReady(actual: LibraryState) !void {
    switch (actual) {
        .ready => {},
        else => {
            std.debug.print("expected ready, found {any}\n", .{actual});
            return error.TestExpectedEqual;
        },
    }
}

fn expectFailed(expected: Failure, actual: LibraryState) !void {
    switch (actual) {
        .failed => |failure| if (!expected.eql(failure)) {
            std.debug.print("expected {any}, found {any}\n", .{ expected, failure });
            for (std.enums.values(FailureStep)) |step| {
                std.debug.print("{t}: expected \"{s}\", found \"{s}\"\n", .{ step, expected.detail.getPtrConst(step).text(), failure.detail.getPtrConst(step).text() });
            }
            return error.TestExpectedEqual;
        },
        else => {
            std.debug.print("expected failed {any}, found {any}\n", .{ expected, actual });
            return error.TestExpectedEqual;
        },
    }
}

fn days(count: i64) std.Io.Duration {
    return .fromSeconds(count * 24 * 60 * 60);
}

const zero_pin_table: Table = table: {
    var table: Table = undefined;
    for (std.meta.tags(BuiltInGrammar)) |grammar| table.set(grammar, .{ .name = @tagName(grammar), .file_name = "unused", .size = 0, .sha256 = @splat(0), .compressed = "" });
    break :table table;
};

test "M33 loader the build id is equal for equal tables and changes when one pin changes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const id = libraries_mod.buildId(&fixture.table);
    for (id) |char| try testing.expect(std.ascii.isDigit(char) or (char >= 'a' and char <= 'f'));
    const copy = fixture.table;
    try testing.expectEqualStrings(&id, &libraries_mod.buildId(&copy));
    var other_stream = fixture.table;
    other_stream.getPtr(.javascript).compressed = "other bytes";
    try testing.expectEqualStrings(&id, &libraries_mod.buildId(&other_stream));
    var other_pin = fixture.table;
    other_pin.getPtr(.sql).sha256[31] ^= 1;
    try testing.expect(!std.mem.eql(u8, &id, &libraries_mod.buildId(&other_pin)));
    const at_comptime = comptime libraries_mod.buildId(&zero_pin_table);
    try testing.expectEqualStrings(&at_comptime, &libraries_mod.buildId(&zero_pin_table));
    try testing.expect(!std.mem.eql(u8, &at_comptime, &id));
}

test "M33 loader an empty store gets the file with mode 0600 in its build folder, all folders with mode 0700, and the state becomes ready" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try testing.expectEqual(null, h.libraries.request(.javascript, .open));
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(h.libraries.request(.javascript, .passive) != null);
    const bytes = try readPath(h.storeFile(.javascript));
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, h.fixture.library, bytes);
    try testing.expectEqual(0o600, try mode(h.storeFile(.javascript)));
    try testing.expectEqual(0o700, try mode(h.storeBuild()));
    try testing.expectEqual(0o700, try mode(h.store));
    try testing.expectEqual(0o700, try mode(std.fs.path.dirname(h.store).?));
    try testing.expectEqual(1, h.counting.files.items.len);
    try testing.expectEqualStrings(h.storeFile(.javascript), h.counting.files.items[0].path);
    try h.expectAllPinned();
    try testing.expectEqual(1, try entryCount(h.store));
    try testing.expectEqual(1, try entryCount(h.storeBuild()));
}

test "M33 loader a build folder open to other users gives store_io in the store and temp_store_foreign in the temp store, and gets no file" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    try std.Io.Dir.cwd().createDirPath(testing.io, h.storeBuild());
    for ([_][]const u8{ std.fs.path.dirname(h.store).?, h.store }) |folder| try setMode(folder, 0o700);
    try setMode(h.storeBuild(), 0o755);
    try expectFailed(.{ .store = .store_io, .temp_store = .store_noexec }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(h.storeBuild()));
    try testing.expectEqual(StoreStatus.foreign, try h.libraries.storeStatus());

    const temp = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer temp.destroy();
    try std.Io.Dir.cwd().createDirPath(testing.io, temp.tempBuild());
    for ([_][]const u8{ temp.userFolder(), temp.tempTarget() }) |folder| try setMode(folder, 0o700);
    try setMode(temp.tempBuild(), 0o755);
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .open }, try temp.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(temp.tempBuild()));
}

test "M33 loader the ready set holds each ready Grammar and no failed or idle one" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try testing.expectEqual(@as(usize, 0), h.libraries.readySet().count());
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(try h.libraries.waitBounded(.css) == .failed);
    const ready = h.libraries.readySet();
    try testing.expectEqual(@as(usize, 1), ready.count());
    try testing.expect(ready.isSet(@intFromEnum(BuiltInGrammar.javascript)));
}

/// Makes `<cache home>/bbr/grammar-libraries` with mode 0700.
fn makeStoreParent(h: *Harness) ![]const u8 {
    const parent = std.fs.path.dirname(h.store).?;
    try std.Io.Dir.cwd().createDirPath(testing.io, parent);
    try setMode(parent, 0o700);
    return parent;
}

test "M33 loader a store folder open to other users gives store_io and gets no file" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    _ = try makeStoreParent(h);
    try std.Io.Dir.cwd().createDir(testing.io, h.store, .default_dir);
    try setMode(h.store, 0o755);
    try expectFailed(.{ .store = .store_io, .temp_store = .store_noexec }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(h.store));
    try testing.expectEqual(0o755, try mode(h.store));
    try testing.expectEqual(StoreStatus.foreign, try h.libraries.storeStatus());
}

test "M33 loader a store folder that is a symlink gives store_io and its target gets no file" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    _ = try makeStoreParent(h);
    const target = h.path(&.{ h.root, "link-target" });
    try std.Io.Dir.cwd().createDir(testing.io, target, .fromMode(0o700));
    try std.Io.Dir.cwd().symLink(testing.io, target, h.store, .{ .is_directory = true });
    try expectFailed(.{ .store = .store_io, .temp_store = .store_noexec }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(target));
    try testing.expectEqual(StoreStatus.foreign, try h.libraries.storeStatus());
}

test "M33 loader a store folder of another owner gives store_io and gets no file" {
    const h = try Harness.create(.{ .memory = .none, .euid = std.c.geteuid() +% 1 });
    defer h.destroy();
    _ = try makeStoreParent(h);
    try std.Io.Dir.cwd().createDir(testing.io, h.store, .fromMode(0o700));
    const failure = switch (try h.libraries.waitBounded(.javascript)) {
        .failed => |failure| failure,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(.store_io, failure.store);
    try testing.expectEqual(0, try entryCount(h.store));
    try testing.expectEqual(StoreStatus.foreign, try h.libraries.storeStatus());
}

test "M33 loader a folder above the cache home that others can write without a sticky bit gives store_io and no file" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    const home = h.path(&.{ h.temp_base, "home" });
    try std.Io.Dir.cwd().createDir(testing.io, home, .default_dir);
    try setMode(home, 0o777);
    try expectFailed(.{ .store = .store_io, .temp_store = .store_noexec }, try h.libraries.waitBounded(.javascript));
    try testing.expect(!exists(h.storeFile(.javascript)));
    try testing.expectEqual(StoreStatus.foreign, try h.libraries.storeStatus());
    try setMode(home, 0o1777);
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqualStrings(h.storeFile(.javascript), h.counting.files.items[0].path);
}

test "M33 loader status reports a store whose bbr folder is a file as cannot be opened" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try writePath(h.path(&.{ h.temp_base, "home", "cache", "bbr" }), "");
    try testing.expectEqual(StoreStatus.cannot_open, try h.libraries.storeStatus());
}

test "M33 loader a damaged store file is replaced and never opened" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try writePath(h.storeFile(.javascript), h.damaged());
    try expectReady(try h.libraries.waitBounded(.javascript));
    const bytes = try readPath(h.storeFile(.javascript));
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, h.fixture.library, bytes);
    try testing.expectEqual(1, h.counting.files.items.len);
    try h.expectAllPinned();
}

test "M33 loader a damaged package file is skipped, the store is used, and the package file stays" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const damaged = h.damaged();
    try writePath(h.packageFile(.javascript), damaged);
    try expectReady(try h.libraries.waitBounded(.javascript));
    const package_bytes = try readPath(h.packageFile(.javascript));
    defer testing.allocator.free(package_bytes);
    try testing.expectEqualSlices(u8, damaged, package_bytes);
    try testing.expect(exists(h.storeFile(.javascript)));
    try testing.expectEqualStrings(h.storeFile(.javascript), h.counting.files.items[0].path);
    try h.expectAllPinned();
}

test "M33 loader a good package file is used, and the store stays empty" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try writePath(h.packageFile(.javascript), h.fixture.library);
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, h.counting.files.items.len);
    try testing.expectEqualStrings(h.packageFile(.javascript), h.counting.files.items[0].path);
    try testing.expect(!exists(h.store));
}

const other_build: BuildId = "00000000000000b2".*;

const minute: std.Io.Duration = .fromSeconds(60);

/// The time `age` after `start`.
fn later(start: std.Io.Timestamp, age: std.Io.Duration) std.Io.Timestamp {
    return .{ .nanoseconds = start.nanoseconds + age.nanoseconds };
}

fn plus(a: std.Io.Duration, b: std.Io.Duration) std.Io.Duration {
    return .{ .nanoseconds = a.nanoseconds + b.nanoseconds };
}

fn minus(a: std.Io.Duration, b: std.Io.Duration) std.Io.Duration {
    return .{ .nanoseconds = a.nanoseconds - b.nanoseconds };
}

/// A build folder `name` in `target` with one file, whose modification time is `age` before `clock_start`.
fn makeBuildFolder(h: *Harness, target: []const u8, name: []const u8, age: std.Io.Duration) ![]const u8 {
    const folder = h.path(&.{ target, name });
    try writePath(h.path(&.{ folder, "bbr-grammar-javascript-00000000000000aa." ++ library_extension }), "old");
    try setAge(folder, age);
    return folder;
}

test "M33 loader the cleanup deletes another build folder older than 31 days and keeps a younger one" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const old = try makeBuildFolder(h, h.store, "00000000000000a1", plus(days(31), minute));
    const young = try makeBuildFolder(h, h.store, "00000000000000a2", minus(days(31), minute));
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(!exists(old));
    try testing.expectEqual(1, try entryCount(young));
    try testing.expect(exists(h.storeFile(.javascript)));
}

test "M33 loader an unpack deletes a partial file older than 1 hour in its own build folder" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const old_partial = h.path(&.{ h.storeBuild(), ".partial-bbr-grammar-css-00000000000000aa." ++ library_extension ++ "-0123456789abcdef" });
    const new_partial = h.path(&.{ h.storeBuild(), ".partial-bbr-grammar-css-00000000000000aa." ++ library_extension ++ "-fedcba9876543210" });
    for ([_][]const u8{ old_partial, new_partial }) |path| try writePath(path, "old");
    try setAge(old_partial, .fromSeconds(2 * 60 * 60));
    try setAge(new_partial, minute);
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(!exists(old_partial));
    try testing.expect(exists(new_partial));
}

/// Loads the fixture from a store file and from a temp store file whose build folder has the
/// age `age` at `clock_start`. Returns the time of each build folder when its open ran.
fn openedFolderTimes(age: std.Io.Duration) ![2]std.Io.Timestamp {
    const store = try Harness.create(.{});
    defer store.destroy();
    const temp = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer temp.destroy();
    try std.Io.Dir.cwd().createDir(testing.io, temp.userFolder(), .fromMode(0o700));
    try std.Io.Dir.cwd().createDir(testing.io, temp.tempTarget(), .fromMode(0o700));
    var times: [2]std.Io.Timestamp = undefined;
    for ([_]struct { *Harness, []const u8 }{ .{ store, store.storeFile(.javascript) }, .{ temp, temp.tempFile(.javascript) } }, &times) |item, *time| {
        const h, const file = item;
        try writePath(file, h.fixture.library);
        const folder = std.fs.path.dirname(file).?;
        try setAge(file, days(40));
        try setAge(folder, age);
        h.counting.clock = clock_start;
        try expectReady(try h.libraries.waitBounded(.javascript));
        try testing.expectEqual(1, h.counting.files.items.len);
        try testing.expectEqualStrings(file, h.counting.files.items[0].path);
        time.* = h.counting.files.items[0].folder_time;
        try testing.expectEqual(time.*, try mtimeOf(folder));
        try testing.expectEqual(ago(days(40)), try mtimeOf(file));
    }
    return times;
}

test "M33 loader a build folder used within the last day keeps its modification time, and its file keeps its own" {
    const age = minus(days(1), minute);
    for (try openedFolderTimes(age)) |time| try testing.expectEqual(ago(age), time);
}

test "M33 loader a build folder older than 1 day gets the clock's time before the open of its file, and its file keeps its own" {
    for (try openedFolderTimes(plus(days(1), minute))) |time| try testing.expectEqual(clock_start, time);
}

test "M33 loader a file in use is never deleted: build B cleans up at day 30 and at day 31 minus 1 minute while build A does not run" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const start = std.Io.Clock.real.now(testing.io);
    h.counting.clock = start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    h.deinitLibraries();
    try h.runBuild(other_build, later(start, days(30)));
    try h.runBuild(other_build, later(start, minus(days(31), minute)));
    try testing.expect(exists(h.storeFile(.javascript)));
    try testing.expect(exists(h.path(&.{ h.store, &other_build, h.fixture.table.get(.javascript).file_name })));
    try testing.expectEqual(later(start, minus(days(31), minute)), try mtimeOf(h.path(&.{ h.store, &other_build })));
}

fn setTime(path: []const u8, time: std.Io.Timestamp) !void {
    try std.Io.Dir.cwd().setTimestamps(testing.io, path, .{ .follow_symlinks = false, .modify_timestamp = .{ .new = time } });
}

test "M33 loader two builds that run in turns for 93 days, each at least once in 30 days, keep both build folders" {
    const h = try Harness.create(.{});
    defer h.destroy();
    h.deinitLibraries();
    const file_name = h.fixture.table.get(.javascript).file_name;
    const builds = [_]BuildId{ h.build_id, other_build };
    // Each folder holds its file before the first run, so no unpack writes the folder and gives
    // it the real time instead of the time of the clock.
    for (builds) |id| {
        try writePath(h.path(&.{ h.store, &id, file_name }), h.fixture.library);
        try setAge(h.path(&.{ h.store, &id }), days(2));
    }
    // Each build touches its folder, uses it again 1 minute less than 1 day later with no touch,
    // and runs again 30 days after that use. In each round, the build that runs first cleans up
    // while the folder of the other build is 31 days minus 1 minute old.
    const a: usize = 0;
    const b: usize = 1;
    const runs = [_]struct { usize, i64, i64, bool }{
        .{ a, 0, 0, true },   .{ b, 0, 0, true },
        .{ a, 1, 1, false },  .{ b, 1, 1, false },
        .{ b, 31, 1, true },  .{ a, 31, 1, true },
        .{ a, 32, 2, false }, .{ b, 32, 2, false },
        .{ a, 62, 2, true },  .{ b, 62, 2, true },
        .{ a, 63, 3, false }, .{ b, 63, 3, false },
        .{ b, 93, 3, true },  .{ a, 93, 3, true },
    };
    const canary = h.path(&.{ h.store, "00000000000000e1" });
    for (runs) |run| {
        const index, const day, const minutes, const cleans = run;
        const at = later(clock_start, minus(days(day), .fromSeconds(minutes * 60)));
        const folder = h.path(&.{ h.store, &builds[index] });
        if (cleans) {
            try writePath(h.path(&.{ canary, "old" }), "old");
            try setTime(canary, .{ .nanoseconds = at.nanoseconds - plus(days(31), minute).nanoseconds });
        }
        const before = try mtimeOf(folder);
        try h.runBuild(builds[index], at);
        try testing.expectEqual(if (cleans) at else before, try mtimeOf(folder));
        if (cleans) try testing.expect(!exists(canary));
        for (builds) |id| try testing.expect(exists(h.path(&.{ h.store, &id, file_name })));
    }
}

/// Opens the folder at `path` and takes `lock` on it, as another process would.
fn holdLock(path: []const u8, lock: std.Io.File.Lock) !std.Io.Dir {
    // Linux opens a folder without `iterate` with `O_PATH`, and `flock` rejects such a handle.
    const dir = try std.Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    errdefer dir.close(testing.io);
    const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try testing.expect(try file.tryLock(testing.io, lock));
    return dir;
}

test "M33 loader the cleanup keeps an old build folder while its build loads, and deletes it at the next cleanup after the load" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const loading = try makeBuildFolder(h, h.store, "00000000000000a1", days(40));
    const held = try holdLock(loading, .shared);
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, try entryCount(loading));
    held.close(testing.io);
    h.deinitLibraries();
    try h.runBuild(other_build, later(clock_start, minute));
    try testing.expect(!exists(loading));
    try testing.expect(exists(h.storeFile(.javascript)));
}

/// The exclusive lock of a cleanup of another process on the own build folder. At the open
/// number `release_at` of the load, before its lock, the cleanup deletes the folder when
/// `delete` is true and ends.
const Cleanup = struct {
    var held: ?std.Io.Dir = null;
    var path: []const u8 = "";
    var release_at: usize = 0;
    var delete = false;
    var opens: std.atomic.Value(usize) = .init(0);

    fn start(build: []const u8, release: usize, delete_folder: bool) !void {
        path = build;
        release_at = release;
        delete = delete_folder;
        opens.store(0, .monotonic);
        held = try holdLock(build, .exclusive);
    }

    fn race(point: libraries_mod.Race) void {
        if (point != .build_opened) return;
        if (opens.fetchAdd(1, .monotonic) + 1 != release_at) return;
        if (delete) std.Io.Dir.cwd().deleteTree(testing.io, path) catch |err| panicOn(err);
        end();
    }

    fn end() void {
        if (held) |dir| dir.close(testing.io);
        held = null;
    }
};

test "M33 loader a load that waits on the cleanup of its build folder makes the folder again and loads from it" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    const build = try makeBuildFolder(h, h.store, &h.build_id, minute);
    try Cleanup.start(build, 2, true);
    defer Cleanup.end();
    h.libraries.loader.race = Cleanup.race;
    try expectReady(try h.libraries.waitBounded(.javascript));
    // The first open finds the lock held, the second the folder deleted, the third a new folder.
    try testing.expectEqual(3, Cleanup.opens.load(.monotonic));
    try testing.expectEqual(1, try entryCount(build));
    try testing.expectEqualStrings(h.storeFile(.javascript), h.counting.files.items[0].path);
}

test "M33 loader a load whose build folder stays locked by a cleanup ends with store_io and goes on to the Memory load" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const build = try makeBuildFolder(h, h.store, &h.build_id, minute);
    try Cleanup.start(build, std.math.maxInt(usize), false);
    defer Cleanup.end();
    h.libraries.loader.race = Cleanup.race;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, h.counting.files.items.len);
    try testing.expectEqual(1, h.counting.memories.items.len);
    try testing.expectEqual(1, try entryCount(build));
}

test "M33 loader a load whose build folder a cleanup unlocks after some tries loads from the store" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const build = try makeBuildFolder(h, h.store, &h.build_id, minute);
    try Cleanup.start(build, 3, false);
    defer Cleanup.end();
    h.libraries.loader.race = Cleanup.race;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(3, Cleanup.opens.load(.monotonic));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqualStrings(h.storeFile(.javascript), h.counting.files.items[0].path);
}

/// A cleanup of another build locks the build folder right after the first try made it, and
/// releases it at the second try.
const LockNew = struct {
    var path: []const u8 = "";
    var held: ?std.Io.Dir = null;
    var opens: std.atomic.Value(usize) = .init(0);

    fn race(point: libraries_mod.Race) void {
        if (point != .build_opened) return;
        switch (opens.fetchAdd(1, .monotonic)) {
            0 => held = holdLock(path, .exclusive) catch |err| panicOn(err),
            1 => if (held) |dir| {
                dir.close(testing.io);
                held = null;
            },
            else => {},
        }
    }
};

test "M33 loader a load that made its build folder still cleans up after a busy lock" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const old = try makeBuildFolder(h, h.store, "00000000000000a1", plus(days(31), minute));
    LockNew.path = h.path(&.{ h.store, &h.build_id });
    LockNew.opens.store(0, .monotonic);
    h.libraries.loader.race = LockNew.race;
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(2, LockNew.opens.load(.monotonic));
    try testing.expect(!exists(old));
}

/// After the open of the cleanup, a cleanup of another process deletes the empty old folder,
/// and a load of a new build makes a folder with the same name.
const Replace = struct {
    var path: []const u8 = "";

    fn race(point: libraries_mod.Race) void {
        if (point != .candidate_opened) return;
        std.Io.Dir.cwd().deleteDir(testing.io, path) catch |err| panicOn(err);
        std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700)) catch |err| panicOn(err);
    }
};

test "M33 loader the cleanup keeps a new build folder that took the name of the old folder it opened" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const old = h.path(&.{ h.store, "00000000000000a1" });
    (try std.Io.Dir.cwd().createDirPathOpen(testing.io, old, .{ .permissions = .fromMode(0o700) })).close(testing.io);
    try setAge(old, days(40));
    Replace.path = old;
    h.libraries.loader.race = Replace.race;
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(exists(old));
}

test "M33 loader two first loads in one process that both see an old build folder run one cleanup" {
    var log_home = testing.tmpDir(.{});
    defer log_home.cleanup();
    const state_home = try log_home.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(state_home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state_home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const h = try Harness.create(.{ .diagnostic = sink.handle(.highlighting, .{}) });
    defer h.destroy();
    _ = try makeBuildFolder(h, h.store, &h.build_id, days(2));
    // A delete in the folder would give it the real time, and a second cleanup would skip it.
    const full = h.path(&.{ h.store, "00000000000000d1" });
    try std.Io.Dir.cwd().createDirPath(testing.io, h.path(&.{ full, "inner" }));
    try setMode(full, 0o700);
    try setAge(full, days(40));
    h.counting.clock = clock_start;
    // Both loads read the folder time before either sets it.
    h.counting.rendezvous = 2;
    _ = h.libraries.request(.javascript, .open);
    _ = h.libraries.request(.css, .open);
    try expectReady(try h.libraries.waitBounded(.javascript));
    _ = try h.libraries.waitBounded(.css);
    var dir = try log_home.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(1, std.mem.count(u8, bytes, "error=DirNotEmpty"));
}

test "M33 loader the cleanup keeps a symlink with a build id name and a build folder open to other users, with their contents" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const open = try makeBuildFolder(h, h.store, "00000000000000c2", days(40));
    try setMode(open, 0o755);
    try setAge(open, days(40));
    const target = try makeBuildFolder(h, h.root, "link-target", days(40));
    const link = h.path(&.{ h.store, "00000000000000c1" });
    try std.Io.Dir.cwd().symLink(testing.io, target, link, .{ .is_directory = true });
    try setAge(link, days(40));
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(exists(link));
    try testing.expectEqual(1, try entryCount(target));
    try testing.expectEqual(1, try entryCount(open));
}

extern "c" fn chown(path: [*:0]const u8, owner: std.posix.uid_t, group: std.posix.gid_t) c_int;

test "M33 loader the cleanup keeps a build folder of another owner with its contents" {
    // Only root can give a folder another owner.
    if (std.c.geteuid() != 0) return error.SkipZigTest;
    const h = try Harness.create(.{});
    defer h.destroy();
    const foreign = try makeBuildFolder(h, h.store, "00000000000000c3", days(40));
    const terminated = try std.fmt.allocPrintSentinel(testing.allocator, "{s}", .{foreign}, 0);
    defer testing.allocator.free(terminated);
    try testing.expectEqual(0, chown(terminated, 65534, 65534));
    try setAge(foreign, days(40));
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, try entryCount(foreign));
}

test "M33 loader a build folder that the cleanup cannot delete leaves the load ready and logs only the cause" {
    var log_home = testing.tmpDir(.{});
    defer log_home.cleanup();
    const state_home = try log_home.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(state_home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state_home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const h = try Harness.create(.{ .diagnostic = sink.handle(.highlighting, .{}) });
    defer h.destroy();
    const full = try makeBuildFolder(h, h.store, "00000000000000d1", days(40));
    try std.Io.Dir.cwd().createDir(testing.io, h.path(&.{ full, "inner" }), .fromMode(0o700));
    try setAge(full, days(40));
    const not_folder = h.path(&.{ h.store, "00000000000000d2" });
    try writePath(not_folder, "file");
    try setAge(not_folder, days(40));
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, try entryCount(full));
    try testing.expect(exists(h.path(&.{ full, "inner" })));
    try testing.expect(exists(not_folder));
    var dir = try log_home.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "error=DirNotEmpty") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "error=NotDir") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, h.temp_base) == null);
}

test "M33 loader without a Memory load, a cache home, or a package file fails, and only an open request retries" {
    const h = try Harness.create(.{ .package = false, .store = false, .memory = .none });
    defer h.destroy();
    const expected: Failure = .{ .store = .no_store, .temp_store = .store_noexec };
    try expectFailed(expected, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, h.counting.checksUnder(h.temp_root));
    try testing.expectEqual(null, h.libraries.request(.javascript, .passive));
    try expectFailed(expected, h.libraries.state(.javascript));
    try testing.expectEqual(1, h.counting.checksUnder(h.temp_root));
    try expectFailed(expected, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(2, h.counting.checksUnder(h.temp_root));
}

/// Fails the test after 10 s instead of hanging it.
fn awaitFlag(flag: *const std.atomic.Value(bool)) !void {
    const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(10));
    while (!flag.load(.acquire)) {
        if (std.Io.Clock.awake.now(testing.io).nanoseconds > deadline.nanoseconds) return error.FlagNotSetWithin10s;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn openFileCount() !usize {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, "/dev/fd", .{ .iterate = true });
    defer dir.close(testing.io);
    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(testing.io)) |_| count += 1;
    return count;
}

test "M33 loader a cancel at the open of the temp build folder closes every folder" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    h.counting.cancel_in_check = h.temp_root;
    const before = try openFileCount();
    try testing.expectEqual(null, h.libraries.request(.javascript, .open));
    try awaitFlag(&h.counting.check_waits);
    h.libraries.group.cancel(testing.io);
    try testing.expect(h.libraries.state(.javascript) == .idle);
    try testing.expect(!exists(h.tempBuild()));
    try testing.expectEqual(before, try openFileCount());
}

test "M33 loader a deinit during an unpack returns and leaves no file with wrong bytes" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const a = h.arena.allocator();
    const large = try a.alloc(u8, 48 << 20);
    @memset(large, 0x5a);
    const pin = testSha256(large);
    const file_name = try std.fmt.allocPrint(a, "bbr-grammar-json-{x}." ++ library_extension, .{pin[0..8]});
    h.fixture.table.set(.json, .{ .name = "json", .file_name = file_name, .size = large.len, .sha256 = pin, .compressed = try xz_stored_stream.write(a, large) });
    try testing.expectEqual(null, h.libraries.request(.json, .open));
    const path = h.path(&.{ h.storeBuild(), file_name });
    for (0..10_000) |_| {
        if (try hasPartial(h.storeBuild()) or exists(path)) break;
        try testing.io.sleep(.fromMicroseconds(200), .awake);
    }
    h.deinitLibraries();
    if (exists(path)) {
        const bytes = try readPath(path);
        defer testing.allocator.free(bytes);
        try testing.expectEqualSlices(u8, &pin, &testSha256(bytes));
    }
}

test "M33 loader ten concurrent requests for one Grammar start one loader task" {
    const h = try Harness.create(.{});
    defer h.destroy();
    var futures: [10]std.Io.Future(?*const c.TSLanguage) = undefined;
    var started: usize = 0;
    defer for (futures[0..started]) |*future| {
        _ = future.await(testing.io);
    };
    for (&futures) |*future| {
        future.* = testing.io.concurrent(GrammarLibraries.request, .{ &h.libraries, .javascript, .open }) catch return error.SkipZigTest;
        started += 1;
    }
    for (futures[0..started]) |*future| _ = future.await(testing.io);
    started = 0;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, h.counting.checksUnder(h.store));
    try testing.expectEqual(1, h.counting.files.items.len);
}

test "M33 loader wait blocks until the load ends and returns its state" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const Waiter = struct {
        state: ?LibraryState = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), libraries: *GrammarLibraries) void {
            self.state = libraries.wait(.javascript);
            self.done.store(true, .release);
        }
    };
    var waiter: Waiter = .{};
    var future = testing.io.concurrent(Waiter.run, .{ &waiter, &h.libraries }) catch return error.SkipZigTest;
    // The wait cannot be canceled, so a return would free the Harness under it.
    awaitFlag(&waiter.done) catch |err| std.debug.panic("wait did not return: {t}", .{err});
    future.await(testing.io);
    try expectReady(waiter.state.?);
}

/// Records each readiness event and the state that `libraries.state` returns inside the call.
const Events = struct {
    libraries: *GrammarLibraries,
    mutex: std.Io.Mutex = .init,
    outcomes: [4]?Outcome = @splat(null),
    states: [4]?LibraryState = @splat(null),
    count: usize = 0,

    fn listener(self: *Events) Listener {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, grammar: BuiltInGrammar, outcome: Outcome) void {
        const self: *Events = @ptrCast(@alignCast(ctx));
        const seen = self.libraries.state(grammar);
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.outcomes[self.count] = outcome;
        self.states[self.count] = seen;
        self.count += 1;
    }

    /// A deadlocked listener never returns, and then `deinit` never returns either, so a timeout panics.
    fn awaitCount(self: *Events, count: usize) !void {
        for (0..10_000) |_| {
            self.mutex.lockUncancelable(testing.io);
            const done = self.count >= count;
            self.mutex.unlock(testing.io);
            if (done) return;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        std.debug.panic("no readiness event after 10 s: the listener call blocks on the state mutex", .{});
    }
};

test "M33 loader the listener gets the readiness event of each attempt outside the state mutex, and none after its removal" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    var events: Events = .{ .libraries = &h.libraries };
    h.libraries.setListener(events.listener());
    _ = h.libraries.request(.javascript, .open);
    try events.awaitCount(1);
    _ = h.libraries.request(.css, .open);
    try events.awaitCount(2);
    h.libraries.setListener(null);
    _ = try h.libraries.waitBounded(.typescript);
    try testing.expectEqual(2, events.count);
    try testing.expect(events.outcomes[0].? == .ready);
    try expectReady(events.states[0].?);
    try expectFailed(.{ .store = .unpack_mismatch }, .{ .failed = events.outcomes[1].?.failed });
    try expectFailed(.{ .store = .unpack_mismatch }, events.states[1].?);
}

/// Holds the listener call of `blocked` until `release`, and records each event in order.
const Gate = struct {
    events: Events,
    blocked: BuiltInGrammar,
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),

    fn listener(self: *Gate) Listener {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, grammar: BuiltInGrammar, outcome: Outcome) void {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        Events.call(&self.events, grammar, outcome);
        if (grammar != self.blocked) return;
        self.entered.store(true, .release);
        for (0..10_000) |_| {
            if (self.released.load(.acquire)) return;
            testing.io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                error.Canceled => {
                    testing.io.recancel();
                    return;
                },
            };
        }
        std.debug.panic("the gate was never released", .{});
    }
};

test "M33 loader a failed attempt shows its state only with its readiness event, so a retry cannot deliver ready before it" {
    const h = try Harness.create(.{ .memory = .none, .fail_file_opens = true });
    defer h.destroy();
    var gate: Gate = .{ .events = .{ .libraries = &h.libraries }, .blocked = .css };
    h.libraries.setListener(gate.listener());
    defer gate.released.store(true, .release);
    _ = h.libraries.request(.css, .open);
    try awaitFlag(&gate.entered);
    _ = h.libraries.request(.javascript, .open);
    for (0..10_000) |_| {
        h.counting.mutex.lockUncancelable(testing.io);
        const opened = h.counting.files.items.len;
        h.counting.mutex.unlock(testing.io);
        if (opened == 1) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    try testing.expect(h.libraries.state(.javascript) == .loading);
    try testing.expectEqual(null, h.libraries.request(.javascript, .open));
    gate.released.store(true, .release);
    try gate.events.awaitCount(2);
    h.counting.fail_file_opens = false;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try gate.events.awaitCount(3);
    try testing.expect(gate.events.outcomes[1].? == .failed);
    try testing.expect(gate.events.outcomes[2].? == .ready);
    try testing.expect(gate.events.states[1].? == .failed);
    try expectReady(gate.events.states[2].?);
}

test "M33 loader the diagnostic log records each failed step, also when a later step succeeds" {
    var log_home = testing.tmpDir(.{});
    defer log_home.cleanup();
    const state_home = try log_home.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(state_home);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", state_home);
    var sink = diagnostics.Sink.init(testing.allocator, testing.io, &env);
    defer sink.deinit();
    try testing.expect(sink.setEnabled(true) == .on);
    const h = try Harness.create(.{ .store_noexec = true, .diagnostic = sink.handle(.highlighting, .{}) });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    var dir = try log_home.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "operation=grammar") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "error=StoreForbidsExec") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, h.root) == null);
    try testing.expect(std.mem.indexOf(u8, bytes, h.temp_base) == null);
}

test "M33 loader a store that forbids executable files gets no file, and the Memory load runs once with the pinned bytes" {
    const h = try Harness.create(.{ .store_noexec = true });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(!exists(h.store));
    try testing.expectEqual(1, h.counting.memories.items.len);
    try testing.expectEqual(0, h.counting.files.items.len);
    try h.expectAllPinned();
}

test "M33 loader without a cache home the Memory load runs once" {
    const h = try Harness.create(.{ .store = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, h.counting.memories.items.len);
    try h.expectAllPinned();
}

test "M33 loader a store file that fails its open falls back to the Memory load and stays" {
    const h = try Harness.create(.{ .fail_file_opens = true });
    defer h.destroy();
    try writePath(h.storeFile(.javascript), h.fixture.library);
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, h.counting.files.items.len);
    try testing.expectEqual(1, h.counting.memories.items.len);
    try testing.expect(exists(h.storeFile(.javascript)));
    try h.expectAllPinned();
}

test "M33 loader without a Memory load a store that forbids executable files fails with no file written" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true });
    defer h.destroy();
    try expectFailed(.{ .store = .store_noexec, .temp_store = .store_noexec }, try h.libraries.waitBounded(.javascript));
    try testing.expect(!exists(h.store));
    try testing.expectEqual(0, try entryCount(h.tempTarget()));
}

test "M33 loader without a Memory load and a cache home the attempt fails with no_store" {
    const h = try Harness.create(.{ .memory = .none, .store = false });
    defer h.destroy();
    try expectFailed(.{ .store = .no_store, .temp_store = .store_noexec }, try h.libraries.waitBounded(.javascript));
}

test "M33 loader a denied Memory load goes on to the temp store" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true });
    defer h.destroy();
    try expectFailed(withDetail(.{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .store_noexec }, .memory, "EACCES"), try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, h.counting.memories.items.len);
}

fn withDetail(failure: Failure, step: FailureStep, text: []const u8) Failure {
    var result = failure;
    result.detail.set(step, .init(text));
    return result;
}

test "M33 loader a store file that fails its open keeps the dlopen text for the status message" {
    const h = try Harness.create(.{ .memory = .none, .fail_file_opens = true });
    defer h.destroy();
    try writePath(h.storeFile(.javascript), h.fixture.library);
    const failure = (try h.libraries.waitBounded(.javascript)).failed;
    try expectFailed(withDetail(.{ .store = .open_failed, .temp_store = .store_noexec }, .store, "injected openFile failure"), .{ .failed = failure });
    var message: std.Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try h.libraries.messageFolders().writeFailureMessage(&message.writer, .javascript, failure);
    const expected = try std.fmt.allocPrint(testing.allocator, "javascript highlighting unavailable: store {s} failed to load the GrammarLibrary (open_failed: injected openFile failure), temp store {s} forbids executable files (store_noexec)", .{ h.storeBuild(), h.tempBuild() });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, message.written());
}

test "M33 loader a Detail keeps a short text and cuts a long one before a UTF-8 sequence" {
    try testing.expectEqualStrings("EACCES", Detail.init("EACCES").text());
    try testing.expectEqualStrings("", Detail.init("").text());
    const exact = "x" ** 200;
    try testing.expectEqualStrings(exact, Detail.init(exact).text());
    const split = "x" ** 199 ++ "\u{e9}" ++ "tail";
    try testing.expectEqualStrings("x" ** 199, Detail.init(split).text());
    const four = "x" ** 197 ++ "\u{1F600}" ++ "tail";
    try testing.expectEqualStrings("x" ** 197, Detail.init(four).text());
    const fits = "x" ** 198 ++ "\u{e9}";
    try testing.expectEqualStrings(fits, Detail.init(fits ++ "tail").text());
}

test "M33 loader Failure.eql compares each detail text and ignores the bytes past it" {
    const base: Failure = .{ .store = .open_failed, .memory = .memory_denied };
    var a = withDetail(base, .memory, "EACCES");
    var b = withDetail(base, .memory, "EACCES");
    @memset(a.detail.getPtr(.memory).bytes[6..], 'a');
    @memset(b.detail.getPtr(.memory).bytes[6..], 'b');
    try testing.expect(a.eql(b));
    try testing.expect(!a.eql(withDetail(base, .memory, "EPERM")));
    try testing.expect(!a.eql(withDetail(base, .store, "EACCES")));
    try testing.expect(!base.eql(withDetail(base, .temp_store, "x")));
    try testing.expect(!base.eql(.{ .store = .open_failed, .memory = .out_of_memory }));
    try testing.expect(!base.eql(.{ .store = .open_failed, .memory = .memory_denied, .foreign = .open }));
}

test "M33 loader an unpack_mismatch ends the attempt before the Memory load and the temp store" {
    const h = try Harness.create(.{ .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectFailed(.{ .store = .unpack_mismatch }, try h.libraries.waitBounded(.css));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqual(0, h.counting.checksUnder(h.temp_root));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader an unpack_mismatch in the store ends the attempt" {
    const h = try Harness.create(.{ .temp_noexec = false });
    defer h.destroy();
    try expectFailed(.{ .store = .unpack_mismatch }, try h.libraries.waitBounded(.css));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqual(0, h.counting.files.items.len);
    try testing.expect(!exists(h.storeFile(.css)));
}

test "M33 loader a Memory load out of memory ends the attempt before the temp store" {
    const h = try Harness.create(.{ .memory = .out_of_memory, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectFailed(withDetail(.{ .store = .store_noexec, .memory = .out_of_memory }, .memory, "ENOMEM"), try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader a memfd_create that returns EACCES runs once and gives memory_denied" {
    const h = try Harness.create(.{ .memory = .memfd_eacces, .store_noexec = true });
    defer h.destroy();
    EaccesMemfd.calls.store(0, .monotonic);
    try expectFailed(withDetail(.{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .store_noexec }, .memory, "EACCES"), try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(1, EaccesMemfd.calls.load(.monotonic));
}

test "M33 loader a store file without tree_sitter_<name> gives missing_symbol and no Memory load" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try writePath(h.storeFile(.typescript), h.fixture.library);
    try expectFailed(.{ .store = .missing_symbol }, try h.libraries.waitBounded(.typescript));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqual(1, h.counting.files.items.len);
}

test "M33 loader a Memory load that succeeds makes no temp store folder" {
    const h = try Harness.create(.{ .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader without a Memory load the temp store gets the file with folder modes 0700 and file mode 0600" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0o700, try mode(h.userFolder()));
    try testing.expectEqual(0o700, try mode(h.tempTarget()));
    try testing.expectEqual(0o700, try mode(h.tempBuild()));
    try testing.expectEqual(0o600, try mode(h.tempFile(.javascript)));
    try testing.expect(!exists(h.store));
    try h.expectAllPinned();
    try testing.expectEqual(1, h.counting.files.items.len);
}

test "M33 loader a denied Memory load unpacks into the temp store" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(exists(h.tempFile(.javascript)));
    try h.expectAllPinned();
}

test "M33 loader a second GrammarLibraries with the same temp root loads with no decode and no write" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    const before = try std.Io.Dir.cwd().statFile(testing.io, h.tempFile(.javascript), .{});
    var counting: Counting = .{ .euid = h.counting.euid, .memory = .none, .memory_dir = h.counting.memory_dir, .noexec = h.counting.noexec };
    defer counting.deinit();
    var second: GrammarLibraries = try .init(testing.allocator, testing.io, &h.fixture.table, counting.loaderOs(), .{
        .package = h.package,
        .store = h.store,
        .temp_root = h.temp_root,
        .target_name = test_target,
        .build_id = libraries_mod.buildId(&h.fixture.table),
    }, .{});
    defer second.deinit();
    try expectReady(try second.waitBounded(.javascript));
    const after = try std.Io.Dir.cwd().statFile(testing.io, h.tempFile(.javascript), .{});
    try testing.expectEqual(before.inode, after.inode);
    try testing.expectEqual(1, counting.files.items.len);
    try testing.expectEqual(1, try entryCount(h.tempBuild()));
}

test "M33 loader a temp store folder of another owner gives temp_store_foreign with .owner and stays as it was" {
    // The temp root of the harness belongs to this user, not to the test euid, so it fails the
    // rule of the root. /tmp belongs to root. The test deletes only a folder that it made.
    var buffer: [64]u8 = undefined;
    const euid: std.posix.uid_t, const folder = while (true) {
        var random: [4]u8 = undefined;
        testing.io.random(&random);
        const euid: std.posix.uid_t = 2_000_000_000 + std.mem.readInt(u32, &random, .little) % 100_000_000;
        const folder = try std.fmt.bufPrint(&buffer, "/tmp/bbr-grammar-libraries-{d}", .{euid});
        std.Io.Dir.cwd().createDir(testing.io, folder, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => |e| return e,
        };
        break .{ euid, folder };
    };
    defer std.Io.Dir.cwd().deleteTree(testing.io, folder) catch {};
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false, .euid = euid, .temp_root = "/tmp" });
    defer h.destroy();
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .{ .owner = std.c.geteuid() } }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(folder));
    try testing.expectEqual(0o700, try mode(folder));
    try testing.expectEqual(0, h.counting.files.items.len);
}

test "M33 loader a temp store folder open to other users gives temp_store_foreign with .open and stays as it was" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try std.Io.Dir.cwd().createDir(testing.io, h.userFolder(), .default_dir);
    try setMode(h.userFolder(), 0o755);
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .open }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0o755, try mode(h.userFolder()));
    try testing.expectEqual(0, try entryCount(h.userFolder()));
}

test "M33 loader a temp store folder that is a symlink gives temp_store_foreign with .symlink" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    const target = h.path(&.{ h.root, "link-target" });
    try std.Io.Dir.cwd().createDir(testing.io, target, .fromMode(0o700));
    try std.Io.Dir.cwd().symLink(testing.io, target, h.userFolder(), .{ .is_directory = true });
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .symlink }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(target));
}

test "M33 loader a temp root that others can write without a sticky bit gives temp_store_foreign with .root_open" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try setMode(h.temp_root, 0o777);
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .root_open }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader a folder above the temp root that others can write without a sticky bit gives temp_store_foreign with .root_open" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try setMode(h.temp_base, 0o777);
    try testing.expectEqualDeep(TempStoreStatus{ .foreign = .root_open }, try h.libraries.tempStoreStatus());
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .root_open }, try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
    try setMode(h.temp_base, 0o1777);
    try expectReady(try h.libraries.waitBounded(.javascript));
}

test "M33 loader a temp root that cannot be written gives store_io" {
    // Root writes into a folder with mode 0555.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try setMode(h.temp_root, 0o555);
    defer setMode(h.temp_root, 0o755) catch {};
    try expectFailed(.{ .store = .store_noexec, .temp_store = .store_io }, try h.libraries.waitBounded(.javascript));
}

test "M33 loader the temp store gets a build folder and deletes another build folder older than 31 days" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try std.Io.Dir.cwd().createDir(testing.io, h.userFolder(), .fromMode(0o700));
    try std.Io.Dir.cwd().createDir(testing.io, h.tempTarget(), .fromMode(0o700));
    const old = try makeBuildFolder(h, h.tempTarget(), "00000000000000a1", plus(days(31), minute));
    const young = try makeBuildFolder(h, h.tempTarget(), "00000000000000a2", minus(days(31), minute));
    const open = try makeBuildFolder(h, h.tempTarget(), "00000000000000c2", days(40));
    try setMode(open, 0o755);
    try setAge(open, days(40));
    h.counting.clock = clock_start;
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expect(!exists(old));
    try testing.expectEqual(1, try entryCount(young));
    try testing.expectEqual(1, try entryCount(open));
    try testing.expectEqual(0o700, try mode(h.tempBuild()));
    try testing.expectEqualStrings(h.tempFile(.javascript), h.counting.files.items[0].path);
}

test "M33 loader when every step fails one status message names the store, the Memory load, and the temp store" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true });
    defer h.destroy();
    const failure = (try h.libraries.waitBounded(.javascript)).failed;
    var message: std.Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try h.libraries.messageFolders().writeFailureMessage(&message.writer, .javascript, failure);
    const expected = try std.fmt.allocPrint(testing.allocator, "javascript highlighting unavailable: store {s} forbids executable files (store_noexec), memory load denied (memory_denied: EACCES), temp store {s} forbids executable files (store_noexec)", .{ h.storeBuild(), h.tempBuild() });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, message.written());
}

fn expectMessage(expected: []const u8, failure: Failure) !void {
    var table: Table = undefined;
    for (std.meta.tags(BuiltInGrammar)) |grammar| table.set(grammar, .{ .name = @tagName(grammar), .file_name = "unused", .size = 0, .sha256 = @splat(0), .compressed = "" });
    var loader_os = native();
    loader_os.euid = 1000;
    var libraries: GrammarLibraries = try .init(testing.allocator, testing.io, &table, loader_os, .{
        .package = null,
        .store = "/home/u/.cache/bbr/grammar-libraries/linux-x86_64",
        .temp_root = "/tmp",
        .target_name = "linux-x86_64",
        .build_id = libraries_mod.buildId(&table),
    }, .{});
    defer libraries.deinit();
    var message: std.Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try libraries.messageFolders().writeFailureMessage(&message.writer, .sql, failure);
    const with_id = try std.mem.replaceOwned(u8, testing.allocator, expected, "<id>", &libraries_mod.buildId(&table));
    defer testing.allocator.free(with_id);
    const real_expected = try std.mem.replaceOwned(u8, testing.allocator, with_id, "/tmp/bbr-grammar-libraries-1000", libraries.tempStoreFolder());
    defer testing.allocator.free(real_expected);
    try testing.expectEqualStrings(real_expected, message.written());
}

test "M33 loader the status message names each step that ran in lookup order" {
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64/<id> forbids executable files (store_noexec), memory load denied (memory_denied), temp store /tmp/bbr-grammar-libraries-1000/linux-x86_64/<id> belongs to uid 1001 (temp_store_foreign)",
        .{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .temp_store_foreign, .foreign = .{ .owner = 1001 } },
    );
    try expectMessage(
        "sql highlighting unavailable: no store, because neither XDG_CACHE_HOME nor HOME is set (no_store), temp store /tmp/bbr-grammar-libraries-1000/linux-x86_64/<id> is a symlink (temp_store_foreign)",
        .{ .store = .no_store, .temp_store = .temp_store_foreign, .foreign = .symlink },
    );
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64/<id> cannot be written or read (store_io), memory load failed to load the GrammarLibrary (open_failed), temp store /tmp/bbr-grammar-libraries-1000/linux-x86_64/<id> is open to other users (temp_store_foreign)",
        .{ .store = .store_io, .memory = .open_failed, .temp_store = .temp_store_foreign, .foreign = .open },
    );
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64/<id> failed to load the GrammarLibrary (open_failed), temp store /tmp/bbr-grammar-libraries-1000/linux-x86_64/<id> sits in a temp root that lets other users rename it (temp_store_foreign)",
        .{ .store = .open_failed, .temp_store = .temp_store_foreign, .foreign = .root_open },
    );
    try expectMessage("sql highlighting unavailable: the embedded GrammarLibrary does not match its pin (unpack_mismatch)", .{ .store = .unpack_mismatch });
    try expectMessage("sql highlighting unavailable: the GrammarLibrary has no tree_sitter_sql (missing_symbol)", .{ .store = .missing_symbol });
    try expectMessage("sql highlighting unavailable: tree_sitter_sql returned no language (null_language)", .{ .store = .null_language });
    try expectMessage("sql highlighting unavailable: the GrammarLibrary has an unsupported Tree-sitter ABI version (abi_mismatch)", .{ .store = .abi_mismatch });
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64/<id> forbids executable files (store_noexec), memory load ran out of memory (out_of_memory)",
        .{ .store = .store_noexec, .memory = .out_of_memory },
    );
}

fn expectFileStatus(h: *Harness, expected: FileState, expected_path: ?[]const u8) !void {
    const status = try h.libraries.fileStatus(testing.allocator, .javascript);
    defer if (status.path) |path| testing.allocator.free(path);
    try testing.expectEqualDeep(expected, status.state);
    if (expected_path) |path| try testing.expectEqualStrings(path, status.path orelse return error.TestExpectedEqual) else try testing.expectEqual(null, status.path);
}

test "M33 loader status reports not unpacked, unpacked, damaged, package damaged, and package without a load" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try expectFileStatus(h, .{ .store = .not_unpacked }, h.storeFile(.javascript));
    try testing.expect(!exists(h.store));
    try expectReady(try h.libraries.waitBounded(.javascript));
    const opens = h.counting.files.items.len;
    try expectFileStatus(h, .{ .store = .unpacked }, h.storeFile(.javascript));
    try writePath(h.storeFile(.javascript), h.damaged());
    try expectFileStatus(h, .{ .store = .damaged }, h.storeFile(.javascript));
    try writePath(h.packageFile(.javascript), h.damaged());
    try expectFileStatus(h, .{ .package_damaged = .damaged }, h.storeFile(.javascript));
    try writePath(h.packageFile(.javascript), h.fixture.library);
    try expectFileStatus(h, .package, h.packageFile(.javascript));
    try testing.expectEqual(opens, h.counting.files.items.len);
}

test "M33 loader status reports temp unpacked and temp damaged with the temp store path" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try testing.expectEqual(StoreStatus.forbids_exec, try h.libraries.storeStatus());
    try testing.expectEqual(TempStoreStatus.not_made, try h.libraries.tempStoreStatus());
    try expectFileStatus(h, .{ .store = .not_unpacked }, h.tempFile(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
    try expectReady(try h.libraries.waitBounded(.javascript));
    try testing.expectEqual(TempStoreStatus.usable, try h.libraries.tempStoreStatus());
    try expectFileStatus(h, .{ .store = .temp_unpacked }, h.tempFile(.javascript));
    try writePath(h.tempFile(.javascript), h.damaged());
    try expectFileStatus(h, .{ .store = .temp_damaged }, h.tempFile(.javascript));
}

test "M33 loader status gives a pinned file on a store that forbids executable files but the temp store path" {
    const h = try Harness.create(.{ .memory = .none, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    h.counting.noexec[0] = h.store;
    try testing.expectEqual(StoreStatus.forbids_exec, try h.libraries.storeStatus());
    try expectFileStatus(h, .{ .store = .unpacked }, h.tempFile(.javascript));
}

test "M33 loader status gives a temp unpacked file the path that the next load uses" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    h.counting.noexec[0] = null;
    try expectFileStatus(h, .{ .store = .temp_unpacked }, h.storeFile(.javascript));
    try writePath(h.tempFile(.javascript), h.damaged());
    try expectFileStatus(h, .{ .store = .temp_damaged }, h.storeFile(.javascript));
}

test "M33 loader status gives no path to a temp unpacked file when a Memory load comes first" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    try expectFileStatus(h, .{ .store = .temp_unpacked }, null);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "M33 loader a FIFO with the name of a GrammarLibrary is damaged without a wait for a writer, and a load replaces it" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    try expectReady(try h.libraries.waitBounded(.javascript));
    const fifo = try testing.allocator.dupeZ(u8, h.storeFile(.javascript));
    defer testing.allocator.free(fifo);
    try std.Io.Dir.cwd().deleteFile(testing.io, fifo);
    try testing.expectEqual(0, mkfifo(fifo, 0o600));
    try expectFileStatus(h, .{ .store = .damaged }, h.storeFile(.javascript));
    try h.runBuild(h.build_id, std.Io.Clock.real.now(testing.io));
    try testing.expectEqual(.file, (try std.Io.Dir.cwd().statFile(testing.io, fifo, .{ .follow_symlinks = false })).kind);
}

test "M33 loader status shows the temp store path under the real temp root before and after a load" {
    const base = try makeTempBase(testing.allocator);
    defer testing.allocator.free(base);
    defer std.Io.Dir.cwd().deleteTree(testing.io, base) catch {};
    const real = try std.fs.path.join(testing.allocator, &.{ base, "real" });
    defer testing.allocator.free(real);
    const link = try std.fs.path.join(testing.allocator, &.{ base, "link" });
    defer testing.allocator.free(link);
    try std.Io.Dir.cwd().createDir(testing.io, real, .fromMode(0o755));
    try std.Io.Dir.cwd().symLink(testing.io, real, link, .{ .is_directory = true });
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false, .temp_root = link });
    defer h.destroy();
    var buffer: [64]u8 = undefined;
    const expected = h.path(&.{ real, try std.fmt.bufPrint(&buffer, user_folder, .{h.counting.euid}), test_target, &h.build_id, h.fixture.table.get(.javascript).file_name });
    try expectFileStatus(h, .{ .store = .not_unpacked }, expected);
    try expectReady(try h.libraries.waitBounded(.javascript));
    try expectFileStatus(h, .{ .store = .temp_unpacked }, expected);
}

test "M33 loader status reports the store line" {
    const usable = try Harness.create(.{});
    defer usable.destroy();
    try testing.expectEqual(StoreStatus.usable, try usable.libraries.storeStatus());
    try testing.expect(!exists(usable.store));
    const no_cache_home = try Harness.create(.{ .store = false });
    defer no_cache_home.destroy();
    try testing.expectEqual(StoreStatus.no_cache_home, try no_cache_home.libraries.storeStatus());
    const noexec = try Harness.create(.{ .store_noexec = true });
    defer noexec.destroy();
    try testing.expectEqual(StoreStatus.forbids_exec, try noexec.libraries.storeStatus());
    try testing.expectEqualStrings("forbids executable files", StoreStatus.forbids_exec.label());
}

test "M33 loader status lines use the words of the SPEC" {
    const lines = [_]struct { []const u8, TempStoreStatus }{
        .{ "usable", .usable },
        .{ "not made", .not_made },
        .{ "forbids executable files", .forbids_exec },
        .{ "belongs to uid 1001", .{ .foreign = .{ .owner = 1001 } } },
        .{ "symlink", .{ .foreign = .symlink } },
        .{ "open to other users", .{ .foreign = .open } },
        .{ "temp root open to other users", .{ .foreign = .root_open } },
    };
    for (lines) |line| {
        const expected, const status = line;
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{status}));
    }
    for (std.meta.tags(StoreStatus), [_][]const u8{ "usable", "no cache home", "forbids executable files", "belongs to another user or is open to other users", "cannot be opened" }) |status, expected| try testing.expectEqualStrings(expected, status.label());
    for (std.meta.tags(StoreFile), [_][]const u8{ "unpacked", "temp unpacked", "not unpacked", "damaged", "temp damaged" }) |file, expected| try testing.expectEqualStrings(expected, file.label());
}

test "M33 loader status reports a temp store that forbids executable files or fails the owner check" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true });
    defer h.destroy();
    try testing.expectEqual(TempStoreStatus.not_made, try h.libraries.tempStoreStatus());
    try std.Io.Dir.cwd().createDir(testing.io, h.userFolder(), .fromMode(0o700));
    try std.Io.Dir.cwd().createDir(testing.io, h.path(&.{ h.userFolder(), test_target }), .fromMode(0o700));
    try testing.expectEqual(TempStoreStatus.forbids_exec, try h.libraries.tempStoreStatus());
    try setMode(h.userFolder(), 0o750);
    try testing.expectEqualDeep(TempStoreStatus{ .foreign = .open }, try h.libraries.tempStoreStatus());
    try testing.expectEqual(0o750, try mode(h.userFolder()));
}

test "M33 loader the owner check with the native LoaderOs accepts a folder with mode 0700 and refuses a symlink to it" {
    const root = try makeTempBase(testing.allocator);
    defer testing.allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    var table: Table = undefined;
    var libraries: GrammarLibraries = try .init(testing.allocator, testing.io, &table, native(), .{ .package = null, .store = null, .temp_root = root, .target_name = test_target, .build_id = @splat('0') }, .{});
    defer libraries.deinit();
    const user = libraries.tempStoreFolder();
    const target = try std.fs.path.join(testing.allocator, &.{ user, test_target });
    defer testing.allocator.free(target);
    const build = try std.fs.path.join(testing.allocator, &.{ target, "0000000000000000" });
    defer testing.allocator.free(build);
    try std.Io.Dir.cwd().createDir(testing.io, user, .fromMode(0o700));
    try std.Io.Dir.cwd().createDir(testing.io, target, .fromMode(0o700));
    try testing.expectEqual(TempStoreStatus.not_made, try libraries.tempStoreStatus());
    try std.Io.Dir.cwd().createDir(testing.io, build, .fromMode(0o700));
    try testing.expectEqual(TempStoreStatus.usable, try libraries.tempStoreStatus());
    const moved = try std.fs.path.join(testing.allocator, &.{ root, "moved" });
    defer testing.allocator.free(moved);
    try std.Io.Dir.cwd().rename(user, std.Io.Dir.cwd(), moved, testing.io);
    try std.Io.Dir.cwd().symLink(testing.io, moved, user, .{ .is_directory = true });
    try testing.expectEqualDeep(TempStoreStatus{ .foreign = .symlink }, try libraries.tempStoreStatus());
}

test "M33 loader the native Memory load on Linux loads the fixture library" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, fixture_options.library, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(bytes);
    var buffer: [512]u8 = undefined;
    var diag: Diagnostic = .init(&buffer);
    const loader_os = native();
    const handle = loader_os.openMemory.?(loader_os.ctx, "bbr-grammar-javascript", bytes, &diag) catch |err| switch (err) {
        // `vm.memfd_noexec=2` or a seccomp filter denies the memfd. The loader then goes on to the temp store.
        error.MemoryDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    const address = loader_os.lookup(loader_os.ctx, handle, "tree_sitter_javascript").?;
    const language_fn: *const fn () callconv(.c) ?*const anyopaque = @ptrCast(@alignCast(address));
    try testing.expect(language_fn() != null);
}
