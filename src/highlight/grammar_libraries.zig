//! GrammarLibraries: finds, checks, unpacks, and loads the GrammarLibrary of each BuiltInGrammar.
//! The M33 SPEC sections "GrammarLibrary store" to "Readiness event" define it.
//! It compiles in both delivery modes. Its table and its `LoaderOs` are parameters.

const std = @import("std");
const builtin = @import("builtin");
const bbr = @import("bbr");
const diagnostics = bbr.diagnostics;
const BuiltInGrammar = @import("grammar_match.zig").BuiltInGrammar;
const Sha256 = std.crypto.hash.sha2.Sha256;
const c = @import("query_predicates.zig").c;
const os = @import("grammar_library_os.zig");

pub const LoaderOs = os.LoaderOs;
pub const OpenError = os.OpenError;
pub const Diagnostic = os.Diagnostic;
pub const native = os.native;
pub const RequestKind = bbr.highlight.RequestKind;

/// One Embedded GrammarLibrary. `main` maps the generated `grammar_libraries` module to it.
pub const Entry = struct {
    /// The tag of `BuiltInGrammar`.
    name: []const u8,
    /// `bbr-grammar-<name>-<first 16 hex digits of sha256>.<dylib|so>`.
    file_name: []const u8,
    /// Bytes of the unpacked GrammarLibrary.
    size: u64,
    /// SHA-256 of the unpacked GrammarLibrary. This is the pin.
    sha256: [32]u8,
    /// One xz stream with one LZMA2 filter.
    compressed: []const u8,
};

pub const Table = std.EnumArray(BuiltInGrammar, Entry);

/// The name of the build folder: 16 lowercase hex digits.
pub const BuildId = [16]u8;

/// The first 16 hex digits of a SHA-256 over each name, a 0 byte, and the pin, in `BuiltInGrammar`
/// order. Two builds share a build folder exactly when they embed the same bytes.
pub fn buildId(table: *const Table) BuildId {
    @setEvalBranchQuota(100_000);
    var hasher: Sha256 = .init(.{});
    for (std.meta.tags(BuiltInGrammar)) |grammar| {
        const entry = table.getPtrConst(grammar);
        hasher.update(entry.name);
        hasher.update(&.{0});
        hasher.update(&entry.sha256);
    }
    return std.fmt.bytesToHex(hasher.finalResult()[0..8], .lower);
}

pub const Folders = struct {
    /// `<exe dir>/../lib/bbr/grammar-libraries/<target_name>`, read only. Null when unknown.
    package: ?[]const u8,
    /// `<cache home>/bbr/grammar-libraries/<target_name>`. Null when no cache home resolves.
    store: ?[]const u8,
    /// `xdg.tempRoot`.
    temp_root: []const u8,
    target_name: []const u8,
    /// `buildId` of the table, computed at comptime by the executable.
    build_id: BuildId,
};

pub const LibraryState = union(enum) {
    /// No request asked for this Grammar since the process started.
    idle,
    /// One loader task runs the lookup order, the check, and the open.
    loading,
    /// Checked and loaded. Never unloaded before the process ends.
    ready: *const c.TSLanguage,
    /// The last attempt failed. The next request of kind `open` starts a new attempt.
    failed: Failure,
};

/// The reason of each step of the lookup order that ran and failed in the last attempt.
pub const Failure = struct {
    /// Steps 1 to 3: the package folder and the store. A reason that says the pinned bytes are
    /// wrong (`unpack_mismatch`, `missing_symbol`, `null_language`, `abi_mismatch`) is here
    /// alone, whichever step found it.
    store: FailureReason,
    /// Step 4, the Memory load. Null when step 4 did not run.
    memory: ?FailureReason = null,
    /// Step 5, the temp store. Null when step 5 did not run.
    temp_store: ?FailureReason = null,
    /// Set when `temp_store` is `temp_store_foreign`.
    foreign: ?Foreign = null,
    /// The `dlerror` text or the errno name of each step, for the status message only.
    detail: std.EnumArray(FailureStep, Detail) = .initFill(.{}),

    pub fn eql(a: Failure, b: Failure) bool {
        if (a.store != b.store or !std.meta.eql(a.memory, b.memory) or !std.meta.eql(a.temp_store, b.temp_store)) return false;
        if (!std.meta.eql(a.foreign, b.foreign)) return false;
        for (std.enums.values(FailureStep)) |step| {
            if (!std.mem.eql(u8, a.detail.getPtrConst(step).text(), b.detail.getPtrConst(step).text())) return false;
        }
        return true;
    }
};

pub const FailureStep = enum { store, memory, temp_store };

/// A copy of the `dlerror` text or the errno name, cut to the buffer.
pub const Detail = struct {
    bytes: [200]u8 = undefined,
    len: u8 = 0,

    /// Cuts a longer text before the UTF-8 sequence that does not fit.
    pub fn init(text_bytes: []const u8) Detail {
        var len = @min(text_bytes.len, 200);
        if (len < text_bytes.len) {
            while (len > 0 and text_bytes[len] & 0xc0 == 0x80) len -= 1;
        }
        var detail: Detail = .{ .len = @intCast(len) };
        @memcpy(detail.bytes[0..len], text_bytes[0..len]);
        return detail;
    }

    pub fn text(self: *const Detail) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Foreign = union(enum) {
    /// The temp root belongs to another user, or others can write it and it has no sticky bit.
    root_open,
    /// The folder is a symlink.
    symlink,
    /// The folder belongs to this user ID.
    owner: std.posix.uid_t,
    /// The folder gives access to group or others.
    open,
};

pub const FailureReason = enum {
    /// No cache home resolves, and the package folder has no good file.
    no_store,
    /// The file system of the store forbids executable mappings.
    store_noexec,
    /// A folder or a file could not be made, written, renamed, or read, or the file read back differs from the pin.
    store_io,
    /// The decoded bytes do not match their pin.
    unpack_mismatch,
    /// Linux: `memfd_create` failed, for example with `vm.memfd_noexec=2`.
    memory_denied,
    out_of_memory,
    /// `dlopen` failed, of a file or of `/proc/self/fd/<fd>`.
    open_failed,
    /// A temp store folder fails the owner check, or the temp root lets other users rename it.
    temp_store_foreign,
    /// `tree_sitter_<name>` is missing.
    missing_symbol,
    /// `tree_sitter_<name>` returned null.
    null_language,
    /// `ts_language_abi_version` is outside the range of the runtime.
    abi_mismatch,
};

/// The readiness event of an attempt.
pub const Outcome = union(enum) { ready, failed: Failure };

/// Gets each readiness event after the state changed. It runs on the loader task under the
/// listener mutex, so after `setListener(null)` returns no call follows. It must not block,
/// because the next event waits on it, and it must not call `wait` or `setListener`.
pub const Listener = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, grammar: BuiltInGrammar, outcome: Outcome) void,
};

/// The store line of `bbr grammar status`.
pub const StoreStatus = enum {
    usable,
    no_cache_home,
    forbids_exec,
    /// `<cache home>/bbr` or a folder above it fails the rule of the temp root, or
    /// `grammar-libraries`, `<target_name>`, or the build folder fails the owner check of the
    /// temp store folders.
    foreign,
    /// A store folder exists but cannot be opened, for example because `<cache home>/bbr` is a file.
    cannot_open,

    pub fn label(self: StoreStatus) []const u8 {
        return switch (self) {
            .usable => "usable",
            .no_cache_home => "no cache home",
            .forbids_exec => "forbids executable files",
            .foreign => "belongs to another user or is open to other users",
            .cannot_open => "cannot be opened",
        };
    }
};

/// The temp store line of `bbr grammar status`.
pub const TempStoreStatus = union(enum) {
    usable,
    not_made,
    forbids_exec,
    foreign: Foreign,

    pub fn format(self: TempStoreStatus, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .usable => try writer.writeAll("usable"),
            .not_made => try writer.writeAll("not made"),
            .forbids_exec => try writer.writeAll("forbids executable files"),
            .foreign => |foreign| switch (foreign) {
                .owner => |uid| try writer.print("belongs to uid {d}", .{uid}),
                .symlink => try writer.writeAll("symlink"),
                .open => try writer.writeAll("open to other users"),
                .root_open => try writer.writeAll("temp root open to other users"),
            },
        }
    }
};

/// Where the store or the temp store stands for one Grammar.
pub const StoreFile = enum {
    unpacked,
    temp_unpacked,
    not_unpacked,
    damaged,
    temp_damaged,

    pub fn label(self: StoreFile) []const u8 {
        return switch (self) {
            .unpacked => "unpacked",
            .temp_unpacked => "temp unpacked",
            .not_unpacked => "not unpacked",
            .damaged => "damaged",
            .temp_damaged => "temp damaged",
        };
    }
};

pub const FileState = union(enum) {
    /// The package folder holds a file that matches the pin.
    package,
    store: StoreFile,
    /// The package folder holds `file_name` with other bytes. bbr skips it.
    package_damaged: StoreFile,
};

pub const FileStatus = struct {
    state: FileState,
    /// The file that a load would use. Null when a load would use no file, as a Memory load does.
    path: ?[]u8,
};

/// The folders that the status message of a failed attempt names. It holds no loader, so the TUI
/// writes the message without the Tree-sitter types of the loader.
pub const MessageFolders = struct {
    store: ?[]const u8,
    temp_store: []const u8,

    /// The status message of a failed attempt, with the reason of each step that ran in lookup order.
    pub fn writeFailureMessage(self: MessageFolders, writer: *std.Io.Writer, grammar: BuiltInGrammar, failure: Failure) std.Io.Writer.Error!void {
        const name = @tagName(grammar);
        try writer.print("{s} highlighting unavailable: ", .{name});
        switch (failure.store) {
            .unpack_mismatch => try writer.writeAll("the embedded GrammarLibrary does not match its pin"),
            .missing_symbol => try writer.print("the GrammarLibrary has no tree_sitter_{s}", .{name}),
            .null_language => try writer.print("tree_sitter_{s} returned no language", .{name}),
            .abi_mismatch => try writer.writeAll("the GrammarLibrary has an unsupported Tree-sitter ABI version"),
            .no_store => try writer.writeAll("no store, because neither XDG_CACHE_HOME nor HOME is set"),
            .store_noexec, .store_io, .memory_denied, .out_of_memory, .open_failed, .temp_store_foreign => |reason| {
                try writer.print("store {s} {s}", .{ self.store orelse "", phrase(reason) });
            },
        }
        try writeReason(writer, failure, .store, failure.store);
        if (failure.memory) |reason| {
            try writer.print(", memory load {s}", .{phrase(reason)});
            try writeReason(writer, failure, .memory, reason);
        }
        if (failure.temp_store) |reason| {
            try writer.print(", temp store {s} ", .{self.temp_store});
            switch (reason) {
                .temp_store_foreign => if (failure.foreign) |foreign| switch (foreign) {
                    .owner => |uid| try writer.print("belongs to uid {d}", .{uid}),
                    .symlink => try writer.writeAll("is a symlink"),
                    .open => try writer.writeAll("is open to other users"),
                    .root_open => try writer.writeAll("sits in a temp root that lets other users rename it"),
                } else try writer.writeAll("fails the owner check"),
                else => try writer.writeAll(phrase(reason)),
            }
            try writeReason(writer, failure, .temp_store, reason);
        }
    }

    /// ` (<reason>)`, or ` (<reason>: <detail>)` when the step kept a `dlerror` text or an errno name.
    fn writeReason(writer: *std.Io.Writer, failure: Failure, step: FailureStep, reason: FailureReason) std.Io.Writer.Error!void {
        const detail = failure.detail.getPtrConst(step).text();
        if (detail.len == 0) return writer.print(" ({t})", .{reason});
        try writer.print(" ({t}: {s})", .{ reason, detail });
    }
};

pub const GrammarLibraries = struct {
    loader: Loader,
    /// Kept out of `Loader`, because `diagnostics.groupConcurrent` rejects a task argument that points at a Handle.
    diagnostic: diagnostics.Handle,
    group: std.Io.Group = .init,
    gpa: std.mem.Allocator,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        table: *const Table,
        loader_os: LoaderOs,
        folders: Folders,
        diagnostic: diagnostics.Handle,
    ) error{OutOfMemory}!GrammarLibraries {
        const grammar_diagnostic = diagnostic.forContext(.grammar, .{}).withLeaf(null);
        // A load gives `dlopen` a path under the real root, so status shows the same path.
        const real_root: ?[:0]u8 = std.Io.Dir.cwd().realPathFileAlloc(io, folders.temp_root, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => raw: {
                io.recancel();
                break :raw null;
            },
            else => |e| raw: {
                _ = grammar_diagnostic.failure(.read, .{ .zig = e }, @src());
                break :raw null;
            },
        };
        defer if (real_root) |path| gpa.free(path);
        const temp_store_folder = try std.fmt.allocPrint(gpa, "{s}/" ++ user_folder, .{ real_root orelse folders.temp_root, loader_os.euid });
        errdefer gpa.free(temp_store_folder);
        const temp_build_folder = try std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ temp_store_folder, folders.target_name, &folders.build_id });
        errdefer gpa.free(temp_build_folder);
        const store_build_folder = if (folders.store) |store| try std.fmt.allocPrint(gpa, "{s}/{s}", .{ store, &folders.build_id }) else null;
        return .{
            .loader = .{
                .io = io,
                .table = table,
                .os = loader_os,
                .folders = folders,
                .temp_store_folder = temp_store_folder,
                .temp_build_folder = temp_build_folder,
                .store_build_folder = store_build_folder,
            },
            .diagnostic = grammar_diagnostic,
            .gpa = gpa,
        };
    }

    /// Cancels and awaits the loader tasks. A canceled unpack leaves at most a `.partial-` file.
    pub fn deinit(self: *GrammarLibraries) void {
        self.group.cancel(self.loader.io);
        self.gpa.free(self.loader.temp_store_folder);
        self.gpa.free(self.loader.temp_build_folder);
        if (self.loader.store_build_folder) |path| self.gpa.free(path);
        self.* = undefined;
    }

    /// The loaded language, or null after it starts at most one loader task. Never blocks on a load.
    pub fn request(self: *GrammarLibraries, grammar: BuiltInGrammar, kind: RequestKind) ?*const c.TSLanguage {
        const loader = &self.loader;
        const slot = loader.slots.getPtr(grammar);
        if (slot.ready.load(.acquire)) |language| return language;
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        switch (slot.state) {
            .ready => |language| return language,
            .loading => return null,
            .failed => if (kind == .passive) return null,
            .idle => {},
        }
        const previous = slot.state;
        slot.state = .loading;
        diagnostics.groupConcurrent(&self.group, loader.io, load, .{ loader, self.diagnostic, grammar }) catch |err| {
            slot.state = previous;
            _ = self.diagnostic.failure(.launch, .{ .zig = err }, @src());
        };
        return null;
    }

    /// A request of kind `open` that blocks until the state leaves `loading`. For CLI callers.
    pub fn wait(self: *GrammarLibraries, grammar: BuiltInGrammar) LibraryState {
        _ = self.request(grammar, .open);
        const loader = &self.loader;
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        while (loader.slots.getPtr(grammar).state == .loading) loader.changed.waitUncancelable(loader.io, &loader.mutex);
        return loader.slots.get(grammar).state;
    }

    /// `wait` for tests. A load that blocks fails the test after 10 s instead of hanging the
    /// test run.
    pub fn waitBounded(self: *GrammarLibraries, grammar: BuiltInGrammar) error{ LoadDidNotEnd, Canceled }!LibraryState {
        _ = self.request(grammar, .open);
        const io = self.loader.io;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(10));
        while (true) {
            const current = self.state(grammar);
            if (current != .loading) return current;
            if (std.Io.Clock.awake.now(io).nanoseconds > deadline.nanoseconds) {
                std.debug.print("the load of {t} did not end within 10 s\n", .{grammar});
                return error.LoadDidNotEnd;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    pub fn state(self: *GrammarLibraries, grammar: BuiltInGrammar) LibraryState {
        const loader = &self.loader;
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        return loader.slots.get(grammar).state;
    }

    /// Each Grammar whose state is `ready`. It takes no lock.
    pub fn readySet(self: *const GrammarLibraries) bbr.highlight.GrammarSet {
        var set: bbr.highlight.GrammarSet = .initEmpty();
        for (std.enums.values(BuiltInGrammar)) |grammar| {
            if (self.loader.slots.getPtrConst(grammar).ready.load(.acquire) != null) set.set(@intFromEnum(grammar));
        }
        return set;
    }

    pub fn setListener(self: *GrammarLibraries, listener: ?Listener) void {
        const loader = &self.loader;
        loader.listener_mutex.lockUncancelable(loader.io);
        defer loader.listener_mutex.unlock(loader.io);
        loader.listener = listener;
    }

    pub fn storeFolder(self: *const GrammarLibraries) ?[]const u8 {
        return self.loader.folders.store;
    }

    /// `<temp root>/bbr-grammar-libraries-<euid>`.
    pub fn tempStoreFolder(self: *const GrammarLibraries) []const u8 {
        return self.loader.temp_store_folder;
    }

    /// `<store>/<build_id>`, where the files of this build live. Null without a cache home.
    pub fn storeBuildFolder(self: *const GrammarLibraries) ?[]const u8 {
        return self.loader.store_build_folder;
    }

    /// `<temp root>/bbr-grammar-libraries-<euid>/<target_name>/<build_id>`.
    pub fn tempBuildFolder(self: *const GrammarLibraries) []const u8 {
        return self.loader.temp_build_folder;
    }

    pub fn messageFolders(self: *const GrammarLibraries) MessageFolders {
        return .{ .store = self.storeBuildFolder(), .temp_store = self.tempBuildFolder() };
    }

    /// Runs the owner check, never makes a folder.
    pub fn storeStatus(self: *const GrammarLibraries) std.Io.Cancelable!StoreStatus {
        const path = self.loader.folders.store orelse return .no_cache_home;
        if (self.loader.forbidsExec(path)) return .forbids_exec;
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        return switch (try openStore(&self.loader, path, .inspect, &path_buffer)) {
            .open => |store| {
                store.close(self.loader.io);
                return .usable;
            },
            .foreign => .foreign,
            .failed => .cannot_open,
            .not_made, .forbids_exec => .usable,
        };
    }

    /// Runs the owner check, never makes a folder. A temp root that cannot be opened reports `not_made`.
    pub fn tempStoreStatus(self: *const GrammarLibraries) std.Io.Cancelable!TempStoreStatus {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        return switch (try openTempStore(&self.loader, .inspect, &path_buffer)) {
            .open => |store| {
                store.close(self.loader.io);
                return .usable;
            },
            .not_made, .failed => .not_made,
            .forbids_exec => .forbids_exec,
            .foreign => |foreign| .{ .foreign = foreign },
        };
    }

    /// Reads and checks files. Never unpacks, never makes a folder, never calls `dlopen`.
    /// The caller owns `path`.
    pub fn fileStatus(self: *const GrammarLibraries, gpa: std.mem.Allocator, grammar: BuiltInGrammar) error{ OutOfMemory, Canceled }!FileStatus {
        const loader = &self.loader;
        const entry = loader.table.getPtrConst(grammar);
        const package = try inspectPackage(loader.io, self.diagnostic, loader.folders.package, entry);
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store: FileCheck = if (loader.folders.store) |path| switch (try openStore(loader, path, .inspect, &store_buffer)) {
            .open => |open| store: {
                defer open.close(loader.io);
                break :store checkFile(loader.io, open.folder(), entry) catch |err| try unreadable(self.diagnostic, err);
            },
            .not_made, .forbids_exec, .foreign, .failed => .missing,
        } else .missing;
        var temp_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var temp_folder: ?[]const u8 = null;
        const temp: FileCheck = switch (try openTempStore(loader, .inspect, &temp_buffer)) {
            .open => |open| temp: {
                defer open.close(loader.io);
                temp_folder = open.path;
                break :temp checkFile(loader.io, open.folder(), entry) catch |err| try unreadable(self.diagnostic, err);
            },
            .not_made, .forbids_exec, .foreign, .failed => .missing,
        };
        const store_file: StoreFile = if (store == .matches)
            .unpacked
        else if (temp == .matches)
            .temp_unpacked
        else if (store == .damaged)
            .damaged
        else if (temp == .damaged)
            .temp_damaged
        else
            .not_unpacked;
        const file_state: FileState = switch (package) {
            .matches => .package,
            .damaged => .{ .package_damaged = store_file },
            .missing => .{ .store = store_file },
        };
        // The state tells which file is on disk. The path follows the lookup order of the next
        // load: a usable store gets the file or an unpack before the Memory load and the temp store.
        const folder: ?[]const u8 = if (file_state == .package)
            loader.folders.package
        else if (try self.storeStatus() == .usable)
            loader.store_build_folder
        else if (loader.os.openMemory != null)
            null
        else switch (try self.tempStoreStatus()) {
            .usable, .not_made => temp_folder orelse loader.temp_build_folder,
            .forbids_exec, .foreign => null,
        };
        return .{ .state = file_state, .path = if (folder) |path| try std.fs.path.join(gpa, &.{ path, entry.file_name }) else null };
    }
};

fn phrase(reason: FailureReason) []const u8 {
    return switch (reason) {
        .store_noexec => "forbids executable files",
        .store_io => "cannot be written or read",
        .open_failed => "failed to load the GrammarLibrary",
        .memory_denied => "denied",
        .out_of_memory => "ran out of memory",
        .no_store, .unpack_mismatch, .temp_store_foreign, .missing_symbol, .null_language, .abi_mismatch => "failed",
    };
}

fn inspectPackage(io: std.Io, diagnostic: diagnostics.Handle, path: ?[]const u8, entry: *const Entry) std.Io.Cancelable!FileCheck {
    var dir = std.Io.Dir.cwd().openDir(io, path orelse return .missing, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => |e| return unreadable(diagnostic, e),
    };
    defer dir.close(io);
    return checkFile(io, .{ .dir = dir, .path = path.?, .follow_symlinks = true }, entry) catch |err| unreadable(diagnostic, err);
}

/// A folder or a file that status cannot read holds no usable file.
fn unreadable(diagnostic: diagnostics.Handle, err: anyerror) std.Io.Cancelable!FileCheck {
    switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            _ = diagnostic.failure(.read, .{ .zig = err }, @src());
            return .missing;
        },
    }
}

const Slot = struct {
    ready: std.atomic.Value(?*const c.TSLanguage) = .init(null),
    /// Guarded by `Loader.mutex`.
    state: LibraryState = .idle,
};

const Loader = struct {
    io: std.Io,
    table: *const Table,
    os: LoaderOs,
    folders: Folders,
    temp_store_folder: []const u8,
    /// For status. A load gives `dlopen` the path that `openTempStore` resolves.
    temp_build_folder: []const u8,
    store_build_folder: ?[]const u8,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// Kept apart from `mutex`, so a request never waits on a listener call.
    listener_mutex: std.Io.Mutex = .init,
    /// Guarded by `listener_mutex`.
    listener: ?Listener = null,
    slots: std.EnumArray(BuiltInGrammar, Slot) = .initFill(.{}),
    /// Set by the first cleanup of each store, so two loader tasks that both set the time of the
    /// build folder clean up once.
    cleaned: std.EnumArray(StoreKind, std.atomic.Value(bool)) = .initFill(.init(false)),
    /// A test acts here on the loader task, as another process can at this point.
    race: ?*const fn (Race) void = null,

    fn finish(loader: *Loader, grammar: BuiltInGrammar, result: Attempt) void {
        const slot = loader.slots.getPtr(grammar);
        // The listener mutex comes first, so no later attempt can change the state and deliver
        // its event before this event.
        loader.listener_mutex.lockUncancelable(loader.io);
        defer loader.listener_mutex.unlock(loader.io);
        loader.mutex.lockUncancelable(loader.io);
        switch (result) {
            .ready => |language| {
                slot.state = .{ .ready = language };
                slot.ready.store(language, .release);
            },
            .failed => |failure| slot.state = .{ .failed = failure },
        }
        loader.changed.broadcast(loader.io);
        loader.mutex.unlock(loader.io);
        if (loader.listener) |listener| listener.call(listener.ctx, grammar, switch (result) {
            .ready => .ready,
            .failed => |failure| .{ .failed = failure },
        });
    }

    fn forbidsExec(loader: *const Loader, path: []const u8) bool {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const terminated = std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0) catch |err| switch (err) {
            error.NoSpaceLeft => return false,
        };
        return loader.os.forbidsExec(loader.os.ctx, terminated);
    }

    fn cancelAttempt(loader: *Loader, grammar: BuiltInGrammar) void {
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        loader.slots.getPtr(grammar).state = .idle;
        loader.changed.broadcast(loader.io);
    }
};

const Attempt = union(enum) { ready: *const c.TSLanguage, failed: Failure };

/// `candidate_opened`: the cleanup opened a candidate and has no lock yet.
/// `build_opened`: a load opened its build folder and has no lock yet.
pub const Race = enum { candidate_opened, build_opened };

fn load(loader: *Loader, diagnostic: diagnostics.Handle, grammar: BuiltInGrammar) std.Io.Cancelable!void {
    const result = attempt(loader, diagnostic, grammar) catch |err| switch (err) {
        error.Canceled => {
            loader.cancelAttempt(grammar);
            return error.Canceled;
        },
    };
    loader.finish(grammar, result);
}

/// The steps of the M33 SPEC section "Lookup order". `store` covers steps 2 and 3.
const Place = enum { package, store, memory, temp_store };
const lookup_order = [_]Place{ .package, .store, .memory, .temp_store };

const Step = union(enum) {
    loaded: *const c.TSLanguage,
    failed: struct { reason: FailureReason, detail: Detail = .{} },
};

fn attempt(loader: *Loader, diagnostic: diagnostics.Handle, grammar: BuiltInGrammar) std.Io.Cancelable!Attempt {
    const run: Run = .{ .loader = loader, .entry = loader.table.getPtrConst(grammar), .diagnostic = diagnostic };
    var failure: Failure = .{ .store = .no_store };
    for (lookup_order) |place| {
        const step = (try run.from(place, &failure.foreign)) orelse continue;
        const failed = switch (step) {
            .loaded => |language| return .{ .ready = language },
            .failed => |failed| failed,
        };
        const reason = failed.reason;
        switch (reason) {
            .unpack_mismatch, .missing_symbol, .null_language, .abi_mismatch => return .{ .failed = .{ .store = reason } },
            else => {},
        }
        const at: FailureStep = switch (place) {
            .package, .store => .store,
            .memory => .memory,
            .temp_store => .temp_store,
        };
        failure.detail.set(at, failed.detail);
        switch (at) {
            .store => failure.store = reason,
            .memory => failure.memory = reason,
            .temp_store => failure.temp_store = reason,
        }
        if (reason == .out_of_memory) return .{ .failed = failure };
    }
    return .{ .failed = failure };
}

/// An open store folder and the absolute path that `dlopen` gets for its files.
const Folder = struct {
    dir: std.Io.Dir,
    path: []const u8,
    /// The store and the temp store open files with `O_NOFOLLOW`. A package may link its files.
    follow_symlinks: bool = false,
};

const FileCheck = enum { missing, damaged, matches };

/// Reads `file_name` and compares its size and SHA-256 with the pin.
fn checkFile(io: std.Io, folder: Folder, entry: *const Entry) !FileCheck {
    // The open of a FIFO waits for a writer, so only a regular file gets to the open.
    const found = folder.dir.statFile(io, entry.file_name, .{ .follow_symlinks = folder.follow_symlinks }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.SymLinkLoop => return .damaged,
        else => |e| return e,
    };
    if (found.kind != .file) return .damaged;
    const file = folder.dir.openFile(io, entry.file_name, .{ .follow_symlinks = folder.follow_symlinks }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.SymLinkLoop, error.IsDir => return .damaged,
        else => |e| return e,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size != entry.size) return .damaged;
    var hasher: Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &.{});
    var total: u64 = 0;
    while (true) {
        const count = reader.interface.readSliceShort(&buffer) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
        };
        if (count == 0) break;
        total += count;
        if (total > entry.size) return .damaged;
        hasher.update(buffer[0..count]);
    }
    return if (total == entry.size and std.mem.eql(u8, &hasher.finalResult(), &entry.sha256)) .matches else .damaged;
}

fn pinMatches(bytes: []const u8, entry: *const Entry) bool {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.mem.eql(u8, &digest, &entry.sha256);
}

/// One attempt for one Grammar on a loader task.
const Run = struct {
    loader: *Loader,
    entry: *const Entry,
    diagnostic: diagnostics.Handle,

    /// Null when the place does not exist in this process or holds no file to try.
    fn from(run: Run, place: Place, foreign: *?Foreign) std.Io.Cancelable!?Step {
        return switch (place) {
            .package => try run.fromPackage(),
            .store => try run.fromStore(),
            .memory => run.fromMemory(),
            .temp_store => try run.fromTempStore(foreign),
        };
    }

    /// Records the cause in the diagnostic log and returns the reason.
    fn note(run: Run, reason: FailureReason, phase: diagnostics.Phase, cause: anyerror, comptime source: std.builtin.SourceLocation) Step {
        _ = run.diagnostic.failure(phase, .{ .zig = cause }, source);
        return .{ .failed = .{ .reason = reason } };
    }

    /// `note` for an error that can be `error.Canceled`, which ends the task instead.
    fn fail(run: Run, reason: FailureReason, phase: diagnostics.Phase, cause: anyerror, comptime source: std.builtin.SourceLocation) std.Io.Cancelable!Step {
        return switch (cause) {
            error.Canceled => error.Canceled,
            else => run.note(reason, phase, cause, source),
        };
    }

    /// The text of `diag` goes only into the Failure, because the log takes no free text.
    fn openFailure(run: Run, err: OpenError, diag: *const Diagnostic) Step {
        var step = switch (err) {
            error.OpenFailed => run.note(.open_failed, .open, err, @src()),
            error.MemoryDenied => run.note(.memory_denied, .open, err, @src()),
            error.OutOfMemory => run.note(.out_of_memory, .open, err, @src()),
        };
        step.failed.detail = .init(diag.text.items);
        return step;
    }

    fn fromPackage(run: Run) std.Io.Cancelable!?Step {
        const io = run.loader.io;
        const path = run.loader.folders.package orelse return null;
        var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return null,
            else => |e| {
                _ = run.diagnostic.failure(.open, .{ .zig = e }, @src());
                return null;
            },
        };
        defer dir.close(io);
        return switch (try run.openChecked(.{ .dir = dir, .path = path, .follow_symlinks = true })) {
            .missing => null,
            .damaged => {
                _ = run.diagnostic.failure(.validate, .{ .zig = error.PackageFileDamaged }, @src());
                return null;
            },
            .step => |step| step,
        };
    }

    fn fromStore(run: Run) std.Io.Cancelable!Step {
        const io = run.loader.io;
        const path = run.loader.folders.store orelse return run.note(.no_store, .open, error.NoCacheHome, @src());
        if (run.loader.forbidsExec(path)) return run.note(.store_noexec, .open, error.StoreForbidsExec, @src());
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        switch (try openStore(run.loader, path, .create, &path_buffer)) {
            .open => |store| {
                defer store.close(io);
                return run.fromFolder(store, .store);
            },
            .foreign => return run.note(.store_io, .open, error.StoreForeign, @src()),
            .forbids_exec => return run.note(.store_noexec, .open, error.StoreForbidsExec, @src()),
            .not_made => return run.note(.store_io, .open, error.FileNotFound, @src()),
            .failed => |err| return run.note(.store_io, .write, err, @src()),
        }
    }

    fn fromMemory(run: Run) ?Step {
        const openMemory = run.loader.os.openMemory orelse return null;
        const entry = run.entry;
        const size: usize = @intCast(entry.size);
        const buffer = std.heap.page_allocator.alloc(u8, size + 1) catch |err| return run.note(.out_of_memory, .decode, err, @src());
        defer std.heap.page_allocator.free(buffer);
        var input: std.Io.Reader = .fixed(entry.compressed);
        var decompress = std.compress.xz.Decompress.init(&input, std.heap.page_allocator, &.{}) catch |err| return run.note(.unpack_mismatch, .decode, err, @src());
        defer decompress.deinit();
        const count = decompress.reader.readSliceShort(buffer) catch |err| switch (err) {
            error.ReadFailed => return run.decodeFailure(decompress.err),
        };
        const decoded = buffer[0..count];
        if (decoded.len != entry.size or !pinMatches(decoded, entry)) return run.note(.unpack_mismatch, .validate, error.PinMismatch, @src());
        var name_buffer: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buffer, "bbr-grammar-{s}", .{entry.name}, 0) catch |err| return run.note(.open_failed, .open, err, @src());
        var diag_buffer: [512]u8 = undefined;
        var diag: Diagnostic = .init(&diag_buffer);
        const handle = openMemory(run.loader.os.ctx, name, decoded, &diag) catch |err| return run.openFailure(err, &diag);
        return run.finishLoad(handle);
    }

    fn fromTempStore(run: Run, foreign: *?Foreign) std.Io.Cancelable!Step {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        switch (try openTempStore(run.loader, .create, &path_buffer)) {
            .open => |store| {
                defer store.close(run.loader.io);
                return run.fromFolder(store, .temp_store);
            },
            .foreign => |kind| {
                foreign.* = kind;
                return run.note(.temp_store_foreign, .open, error.TempStoreForeign, @src());
            },
            .forbids_exec => return run.note(.store_noexec, .open, error.StoreForbidsExec, @src()),
            .not_made => return run.note(.store_io, .open, error.FileNotFound, @src()),
            .failed => |err| return run.note(.store_io, .open, err, @src()),
        }
    }

    /// Steps 2 and 3 in the build folder of the store or the temp store: a good file, or an
    /// unpack and a check of the new file.
    fn fromFolder(run: Run, store: Store, kind: StoreKind) std.Io.Cancelable!Step {
        if (store.unlocked) |err| _ = run.diagnostic.failure(.open, .{ .zig = err }, @src());
        if ((store.made or try run.touchBuild(store)) and !run.loader.cleaned.getPtr(kind).swap(true, .monotonic)) {
            try run.deleteOldBuilds(store.target);
        }
        const folder = store.folder();
        switch (try run.openChecked(folder)) {
            .step => |step| return step,
            .missing, .damaged => {},
        }
        if (try run.unpack(folder)) |failed| return failed;
        return switch (try run.openChecked(folder)) {
            .step => |step| step,
            .missing, .damaged => run.note(.store_io, .read, error.ReadBackMismatch, @src()),
        };
    }

    const Found = union(enum) { missing, damaged, step: Step };

    /// Sets the time of the build folder to the clock when the folder is older than 1 day.
    /// True when it set the time.
    fn touchBuild(run: Run, store: Store) std.Io.Cancelable!bool {
        const io = run.loader.io;
        const stat = store.build.stat(io) catch |err| {
            try run.cleanupFailure(err);
            return false;
        };
        // The cleanup follows each touch, so a touch at most once a day keeps a warm start from
        // listing `<target_name>/`. A build folder used in the last 30 days is then at most
        // 31 days old, and the cleanup of another build keeps it.
        const now = run.loader.os.now(run.loader.os.ctx, io);
        if (now.nanoseconds - stat.mtime.nanoseconds <= std.time.ns_per_day) return false;
        asFile(store.build).setTimestamps(io, .{
            .access_timestamp = .{ .new = now },
            .modify_timestamp = .{ .new = now },
        }) catch |err| {
            _ = try run.fail(.store_io, .write, err, @src());
            return false;
        };
        return true;
    }

    /// Deletes each other build folder in `<target_name>/` that is older than 31 days.
    fn deleteOldBuilds(run: Run, target: std.Io.Dir) std.Io.Cancelable!void {
        const io = run.loader.io;
        const now = run.loader.os.now(run.loader.os.ctx, io);
        var iterator = target.iterate();
        while (iterator.next(io) catch |err| return run.cleanupFailure(err)) |item| {
            if (!isBuildId(item.name) or std.mem.eql(u8, item.name, &run.loader.folders.build_id)) continue;
            try run.deleteOldBuild(target, item.name, now);
        }
    }

    /// A symlink, a folder of another owner, or a folder open to group or others stays. Inside
    /// the folder, only regular files go. A folder whose build holds its lock stays.
    fn deleteOldBuild(run: Run, target: std.Io.Dir, name: []const u8, now: std.Io.Timestamp) std.Io.Cancelable!void {
        const io = run.loader.io;
        const build = switch (try openPrivate(run.loader, target, name, false)) {
            .open => |open| open.dir,
            .foreign => return,
            .not_made => return run.cleanupFailure(error.FileNotFound),
            .failed => |err| return run.cleanupFailure(err),
        };
        // The lock stays until after `deleteDir`, so a load that opened the folder before finds
        // it locked and then gone.
        defer build.close(io);
        if (run.loader.race) |race| race(.candidate_opened);
        const locked = asFile(build).tryLock(io, .exclusive) catch |err| return run.cleanupFailure(err);
        if (!locked) return;
        const stat = build.stat(io) catch |err| return run.cleanupFailure(err);
        if (now.nanoseconds - stat.mtime.nanoseconds <= max_build_age.nanoseconds) return;
        var iterator = build.iterate();
        while (iterator.next(io) catch |err| return run.cleanupFailure(err)) |item| {
            const kind = if (item.kind != .unknown) item.kind else (build.statFile(io, item.name, .{ .follow_symlinks = false }) catch |err| {
                try run.cleanupFailure(err);
                continue;
            }).kind;
            if (kind == .file) build.deleteFile(io, item.name) catch |err| try run.cleanupFailure(err);
        }
        // Another cleanup can delete the folder before the lock, and a new load can then make a
        // folder with the same name.
        if (!(isLinked(io, target, name, build) catch |err| return run.cleanupFailure(err))) return;
        target.deleteDir(io, name) catch |err| try run.cleanupFailure(err);
    }

    /// The one path from a file to `openFile`: the pin check, the open, and `finishLoad`.
    fn openChecked(run: Run, folder: Folder) std.Io.Cancelable!Found {
        const io = run.loader.io;
        const entry = run.entry;
        switch (checkFile(io, folder, entry) catch |err| return .{ .step = try run.fail(.store_io, .read, err, @src()) }) {
            .missing => return .missing,
            .damaged => return .damaged,
            .matches => {},
        }
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}", .{ folder.path, entry.file_name }, 0) catch |err| return .{ .step = run.note(.store_io, .open, err, @src()) };
        var diag_buffer: [512]u8 = undefined;
        var diag: Diagnostic = .init(&diag_buffer);
        const handle = run.loader.os.openFile(run.loader.os.ctx, path, &diag) catch |err| return .{ .step = run.openFailure(err, &diag) };
        return .{ .step = run.finishLoad(handle) };
    }

    /// Looks up `tree_sitter_<name>`, calls it, and checks the language. Every open ends here.
    fn finishLoad(run: Run, handle: *anyopaque) Step {
        var symbol_buffer: [64]u8 = undefined;
        const symbol = std.fmt.bufPrintSentinel(&symbol_buffer, "tree_sitter_{s}", .{run.entry.name}, 0) catch |err| return run.note(.missing_symbol, .validate, err, @src());
        const address = run.loader.os.lookup(run.loader.os.ctx, handle, symbol) orelse return run.note(.missing_symbol, .validate, error.MissingLanguageSymbol, @src());
        const language_fn: *const fn () callconv(.c) ?*const c.TSLanguage = @ptrCast(@alignCast(address));
        const language = language_fn() orelse return run.note(.null_language, .validate, error.NullLanguage, @src());
        const abi = c.ts_language_abi_version(language);
        if (abi < c.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION or abi > c.TREE_SITTER_LANGUAGE_VERSION) return run.note(.abi_mismatch, .validate, error.TreeSitterAbiMismatch, @src());
        return .{ .loaded = language };
    }

    fn decodeFailure(run: Run, err: ?std.compress.xz.Decompress.Error) Step {
        const cause = err orelse error.ReadFailed;
        return switch (cause) {
            error.OutOfMemory => run.note(.out_of_memory, .decode, cause, @src()),
            else => run.note(.unpack_mismatch, .decode, cause, @src()),
        };
    }

    /// Streams the decoder output into a new `.partial-` file and renames it to `file_name`,
    /// so the file of the pin never holds other bytes. Null when the file is in place.
    fn unpack(run: Run, folder: Folder) std.Io.Cancelable!?Step {
        const io = run.loader.io;
        const entry = run.entry;
        var random: [8]u8 = undefined;
        io.random(&random);
        var name_buffer: [std.fs.max_name_bytes]u8 = undefined;
        const partial = std.fmt.bufPrint(&name_buffer, ".partial-{s}-{x}", .{ entry.file_name, random }) catch |err| return run.note(.store_io, .write, err, @src());
        const file = folder.dir.createFile(io, partial, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| return try run.fail(.store_io, .write, err, @src());
        var renamed = false;
        defer {
            file.close(io);
            if (!renamed) {
                const protection = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(protection);
                folder.dir.deleteFile(io, partial) catch |err| {
                    _ = run.diagnostic.failure(.cleanup, .{ .zig = err }, @src());
                };
            }
        }
        if (try run.writeDecoded(file)) |failed| return failed;
        folder.dir.rename(partial, folder.dir, entry.file_name, io) catch |err| return try run.fail(.store_io, .write, err, @src());
        renamed = true;
        try run.deleteOldPartials(folder);
        return null;
    }

    /// Hashes the decoder output while it writes it. Null when the bytes match the pin.
    fn writeDecoded(run: Run, file: std.Io.File) std.Io.Cancelable!?Step {
        const io = run.loader.io;
        const entry = run.entry;
        var input: std.Io.Reader = .fixed(entry.compressed);
        var decompress = std.compress.xz.Decompress.init(&input, std.heap.page_allocator, &.{}) catch |err| return run.note(.unpack_mismatch, .decode, err, @src());
        defer decompress.deinit();
        var write_buffer: [64 * 1024]u8 = undefined;
        var writer = file.writerStreaming(io, &write_buffer);
        var chunk: [64 * 1024]u8 = undefined;
        var hasher: Sha256 = .init(.{});
        var total: u64 = 0;
        while (true) {
            const count = decompress.reader.readSliceShort(&chunk) catch |err| switch (err) {
                error.ReadFailed => return run.decodeFailure(decompress.err),
            };
            if (count == 0) break;
            total += count;
            if (total > entry.size) return run.note(.unpack_mismatch, .validate, error.PinMismatch, @src());
            hasher.update(chunk[0..count]);
            writer.interface.writeAll(chunk[0..count]) catch |err| switch (err) {
                error.WriteFailed => return try run.fail(.store_io, .write, writer.err.?, @src()),
            };
        }
        writer.interface.flush() catch |err| switch (err) {
            error.WriteFailed => return try run.fail(.store_io, .write, writer.err.?, @src()),
        };
        if (total != entry.size or !std.mem.eql(u8, &hasher.finalResult(), &entry.sha256)) return run.note(.unpack_mismatch, .validate, error.PinMismatch, @src());
        return null;
    }

    /// Deletes each `.partial-` file older than 1 hour in the build folder. A crash during an
    /// unpack leaves one.
    fn deleteOldPartials(run: Run, folder: Folder) std.Io.Cancelable!void {
        const io = run.loader.io;
        const now = run.loader.os.now(run.loader.os.ctx, io);
        var iterator = folder.dir.iterate();
        while (iterator.next(io) catch |err| return run.cleanupFailure(err)) |item| {
            if (!std.mem.startsWith(u8, item.name, ".partial-")) continue;
            const stat = folder.dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch |err| {
                try run.cleanupFailure(err);
                continue;
            };
            if (stat.kind != .file or now.nanoseconds - stat.mtime.nanoseconds <= std.time.ns_per_hour) continue;
            folder.dir.deleteFile(io, item.name) catch |err| try run.cleanupFailure(err);
        }
    }

    fn cleanupFailure(run: Run, err: anyerror) std.Io.Cancelable!void {
        switch (err) {
            error.Canceled => return error.Canceled,
            else => _ = run.diagnostic.failure(.cleanup, .{ .zig = err }, @src()),
        }
    }
};

/// 30 days plus the 1-day touch interval, so a build folder used in the last 30 days stays.
const max_build_age: std.Io.Duration = .fromSeconds(31 * 24 * 60 * 60);

fn isBuildId(name: []const u8) bool {
    if (name.len != @sizeOf(BuildId)) return false;
    for (name) |char| if (!std.ascii.isDigit(char) and !(char >= 'a' and char <= 'f')) return false;
    return true;
}

const StoreKind = enum { store, temp_store };

const build_lock_tries = 20;

/// For `flock` and `futimens` on an open folder.
fn asFile(dir: std.Io.Dir) std.Io.File {
    return .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
}

/// The open build folder of the store or the temp store, in its open `<target_name>` folder.
/// For a load, `build` holds a shared lock until `close`, so no cleanup deletes the folder.
const Store = struct {
    target: std.Io.Dir,
    build: std.Io.Dir,
    /// The absolute path of `build` that `dlopen` gets.
    path: []const u8,
    /// True when this open made the build folder.
    made: bool,
    /// The cause when the load could not lock `build`.
    unlocked: ?anyerror = null,

    fn folder(store: Store) Folder {
        return .{ .dir = store.build, .path = store.path };
    }

    fn close(store: Store, io: std.Io) void {
        store.build.close(io);
        store.target.close(io);
    }
};

const Opened = union(enum) {
    open: Store,
    not_made,
    forbids_exec,
    foreign: Foreign,
    failed: anyerror,
};

const Purpose = enum { create, inspect };

/// The six steps of the M33 SPEC section "Temp store", and the rule of the root for each folder
/// above the real root. `inspect` makes no folder.
/// Nothing reads or changes a folder that fails the check.
fn openTempStore(loader: *const Loader, purpose: Purpose, path_buffer: []u8) std.Io.Cancelable!Opened {
    const io = loader.io;
    var root = std.Io.Dir.cwd().openDir(io, loader.folders.temp_root, .{}) catch |err| return failedOpen(err);
    defer root.close(io);
    const root_owner = os.owner(root.handle) catch |err| return failedOpen(err);
    if (othersCanRename(root_owner, loader.os.euid)) return .{ .foreign = .root_open };
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = root.realPath(io, &root_buffer) catch |err| return failedOpen(err);
    const real_root = root_buffer[0..root_len];
    if (ancestorsLetOthersRename(real_root, loader.os.euid) catch |err| return failedOpen(err)) return .{ .foreign = .root_open };
    var name_buffer: [64]u8 = undefined;
    const user = std.fmt.bufPrint(&name_buffer, user_folder, .{loader.os.euid}) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable,
    };
    const user_dir = switch (try openPrivate(loader, root, user, purpose == .create)) {
        .open => |open| open.dir,
        else => |other| return other.unopened(),
    };
    defer user_dir.close(io);
    const target_dir = switch (try openPrivate(loader, user_dir, loader.folders.target_name, purpose == .create)) {
        .open => |open| open.dir,
        else => |other| return other.unopened(),
    };
    const path = std.fmt.bufPrint(path_buffer, "{s}/{s}/{s}", .{ real_root, user, loader.folders.target_name }) catch |err| return closeOpened(io, target_dir, .{ .failed = err });
    if (loader.forbidsExec(path)) return closeOpened(io, target_dir, .forbids_exec);
    return openBuild(loader, target_dir, path_buffer, path.len, purpose);
}

/// Opens the build folder in the checked `<target_name>` folder, whose path fills
/// `path_buffer[0..target_len]`. Takes `target`, and closes it unless the result is `open`.
/// For `create`, it takes a shared lock on the build folder.
fn openBuild(loader: *const Loader, target: std.Io.Dir, path_buffer: []u8, target_len: usize, purpose: Purpose) std.Io.Cancelable!Opened {
    const io = loader.io;
    errdefer target.close(io);
    const id = &loader.folders.build_id;
    // A cleanup holds the lock only while it checks and deletes the folder. When it deleted the
    // folder, the next open makes a new one, which is too young for any cleanup.
    var unlocked: ?anyerror = null;
    var cause: anyerror = undefined;
    // A later try finds the folder that an earlier try made, but this process still made it.
    var made = false;
    const build = for (0..build_lock_tries) |try_index| {
        const build = switch (try openPrivate(loader, target, id, purpose == .create)) {
            .open => |open| open,
            else => |other| return closeOpened(io, target, other.unopened()),
        };
        made = made or build.made;
        if (purpose == .inspect) break build;
        if (loader.race) |race| race(.build_opened);
        const lock = lockBuild(io, target, id, build.dir) catch |err| {
            build.dir.close(io);
            return closeOpened(io, target, try failedOpen(err));
        };
        switch (lock) {
            .locked => break build,
            .unlocked => |err| {
                unlocked = err;
                break build;
            },
            .gone => cause = error.BuildFolderGone,
            .busy => cause = error.BuildFolderBusy,
        }
        build.dir.close(io);
        if (lock == .gone or try_index + 1 == build_lock_tries) continue;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return closeOpened(io, target, .{ .failed = cause });
    const path = std.fmt.bufPrint(path_buffer[target_len..], "/{s}", .{id}) catch |err| {
        build.dir.close(io);
        return closeOpened(io, target, .{ .failed = err });
    };
    return .{ .open = .{ .target = target, .build = build.dir, .path = path_buffer[0 .. target_len + path.len], .made = made, .unlocked = unlocked } };
}

const BuildLock = union(enum) {
    locked,
    /// A cleanup holds the lock.
    busy,
    /// A cleanup deleted the folder before the lock.
    gone,
    /// `flock` failed with another error. The load goes on without the lock. A cleanup that
    /// gets the same error skips the folder.
    unlocked: anyerror,
};

/// Takes a shared lock on `build` without a wait, so a stopped cleanup cannot block the load.
fn lockBuild(io: std.Io, target: std.Io.Dir, id: []const u8, build: std.Io.Dir) !BuildLock {
    const locked = asFile(build).tryLock(io, .shared) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return .{ .unlocked = e },
    };
    if (!locked) return .busy;
    return if (try isLinked(io, target, id, build)) .locked else .gone;
}

/// True when `name` in `parent` is still the folder `dir`. A deleted folder can give its inode
/// number to a new folder, so a folder without links never matches. Linux gives a deleted
/// folder 0 links, macOS keeps its count.
fn isLinked(io: std.Io, parent: std.Io.Dir, name: []const u8, dir: std.Io.Dir) !bool {
    const own = try dir.stat(io);
    if (own.nlink == 0) return false;
    const linked = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return linked.inode == own.inode;
}

/// The rule of the temp root: the owner is the user or root, and only a sticky bit allows
/// group or others to write.
fn othersCanRename(found: os.Owner, euid: std.posix.uid_t) bool {
    if (found.uid != euid and found.uid != 0) return true;
    return found.mode & 0o022 != 0 and found.mode & 0o1000 == 0;
}

/// `dlopen` gets a path under `real_root`, so a folder above it that fails the rule of the root
/// would let another user swap the tree after the check.
fn ancestorsLetOthersRename(real_root: []const u8, euid: std.posix.uid_t) !bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var path = real_root;
    while (std.fs.path.dirname(path)) |parent| : (path = parent) {
        const terminated = try std.fmt.bufPrintSentinel(&buffer, "{s}", .{parent}, 0);
        if (othersCanRename(try os.pathOwner(terminated), euid)) return true;
    }
    return false;
}

/// Opens the store. `<cache home>/bbr` is shared with other features, so it and each folder
/// above it get only the rule of the temp root. `grammar-libraries` and `<target_name>` belong
/// to this feature and get the rule of the temp store folders.
fn openStore(loader: *const Loader, path: []const u8, purpose: Purpose, path_buffer: []u8) std.Io.Cancelable!Opened {
    const io = loader.io;
    const owned = std.fs.path.dirname(path) orelse return .{ .failed = error.BadPathName };
    const shared = std.fs.path.dirname(owned) orelse return .{ .failed = error.BadPathName };
    var shared_dir = switch (purpose) {
        .create => std.Io.Dir.cwd().createDirPathOpen(io, shared, .{ .permissions = .fromMode(0o700) }) catch |err| return failedOpen(err),
        .inspect => std.Io.Dir.cwd().openDir(io, shared, .{}) catch |err| switch (err) {
            error.FileNotFound => return .not_made,
            else => |e| return failedOpen(e),
        },
    };
    defer shared_dir.close(io);
    const shared_owner = os.owner(shared_dir.handle) catch |err| return failedOpen(err);
    if (othersCanRename(shared_owner, loader.os.euid)) return .{ .foreign = .root_open };
    var shared_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const shared_len = shared_dir.realPath(io, &shared_buffer) catch |err| return failedOpen(err);
    const real_shared = shared_buffer[0..shared_len];
    if (ancestorsLetOthersRename(real_shared, loader.os.euid) catch |err| return failedOpen(err)) return .{ .foreign = .root_open };
    const owned_dir = switch (try openPrivate(loader, shared_dir, std.fs.path.basename(owned), purpose == .create)) {
        .open => |open| open.dir,
        else => |other| return other.unopened(),
    };
    defer owned_dir.close(io);
    const store = try openPrivate(loader, owned_dir, std.fs.path.basename(path), purpose == .create);
    const store_dir = switch (store) {
        .open => |open| open.dir,
        else => return store.unopened(),
    };
    const real_path = std.fmt.bufPrint(path_buffer, "{s}/{s}/{s}", .{ real_shared, std.fs.path.basename(owned), std.fs.path.basename(path) }) catch |err| return closeOpened(io, store_dir, .{ .failed = err });
    return openBuild(loader, store_dir, path_buffer, real_path.len, purpose);
}

const Private = union(enum) {
    open: struct { dir: std.Io.Dir, made: bool },
    not_made,
    foreign: Foreign,
    failed: anyerror,

    fn unopened(private: Private) Opened {
        return switch (private) {
            .open => unreachable,
            .not_made => .not_made,
            .foreign => |foreign| .{ .foreign = foreign },
            .failed => |err| .{ .failed = err },
        };
    }
};

/// Opens `name` in `parent` as a folder that belongs to the user and gives no access to others.
fn openPrivate(loader: *const Loader, parent: std.Io.Dir, name: []const u8, create: bool) std.Io.Cancelable!Private {
    const io = loader.io;
    var made = false;
    if (create) {
        if (parent.createDir(io, name, .fromMode(0o700))) {
            made = true;
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            error.Canceled => return error.Canceled,
            else => |e| return .{ .failed = e },
        }
    }
    const dir = parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SymLinkLoop => return .{ .foreign = .symlink },
        // macOS gives ENOTDIR, not ELOOP, for O_NOFOLLOW | O_DIRECTORY on a symlink.
        error.NotDir => {
            const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |e| return switch (e) {
                error.Canceled => error.Canceled,
                else => .{ .failed = e },
            };
            return if (stat.kind == .sym_link) .{ .foreign = .symlink } else .{ .failed = err };
        },
        error.FileNotFound => return if (create) .{ .failed = err } else .not_made,
        else => |e| return .{ .failed = e },
    };
    const found = os.owner(dir.handle) catch |err| return closePrivate(io, dir, .{ .failed = err });
    if (found.uid != loader.os.euid) return closePrivate(io, dir, .{ .foreign = .{ .owner = found.uid } });
    if (found.mode & 0o077 != 0) return closePrivate(io, dir, .{ .foreign = .open });
    return .{ .open = .{ .dir = dir, .made = made } };
}

fn closePrivate(io: std.Io, dir: std.Io.Dir, result: Private) Private {
    dir.close(io);
    return result;
}

fn failedOpen(err: anyerror) std.Io.Cancelable!Opened {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => .{ .failed = err },
    };
}

fn closeOpened(io: std.Io, dir: std.Io.Dir, result: Opened) Opened {
    dir.close(io);
    return result;
}

/// `bbr-grammar-libraries-<euid>`, the folder of the user in the temp root.
const user_folder = "bbr-grammar-libraries-{d}";
