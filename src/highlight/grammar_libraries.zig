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

pub const Folders = struct {
    /// `<exe dir>/../lib/bbr/grammar-libraries/<target_name>`, read only. Null when unknown.
    package: ?[]const u8,
    /// `<cache home>/bbr/grammar-libraries/<target_name>`. Null when no cache home resolves.
    store: ?[]const u8,
    /// `xdg.tempRoot`.
    temp_root: []const u8,
    target_name: []const u8,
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

/// Gets each readiness event. It runs on the loader task under the loader mutex, so after
/// `setListener(null)` returns no call follows. It must not call back into `GrammarLibraries`.
pub const Listener = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, grammar: BuiltInGrammar, outcome: Outcome) void,
};

/// The store line of `bbr grammar status`.
pub const StoreStatus = enum {
    usable,
    no_cache_home,
    forbids_exec,

    pub fn label(self: StoreStatus) []const u8 {
        return switch (self) {
            .usable => "usable",
            .no_cache_home => "no cache home",
            .forbids_exec => "forbids executable files",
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
        const temp_store_folder = try std.fmt.allocPrint(gpa, "{s}/" ++ user_folder, .{ folders.temp_root, loader_os.euid });
        return .{
            .loader = .{ .io = io, .table = table, .os = loader_os, .folders = folders, .temp_store_folder = temp_store_folder },
            .diagnostic = diagnostic.forContext(.grammar, .{}).withLeaf(null),
            .gpa = gpa,
        };
    }

    /// Cancels and awaits the loader tasks. A canceled unpack leaves at most a `.partial-` file.
    pub fn deinit(self: *GrammarLibraries) void {
        self.group.cancel(self.loader.io);
        self.gpa.free(self.loader.temp_store_folder);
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

    pub fn state(self: *GrammarLibraries, grammar: BuiltInGrammar) LibraryState {
        const loader = &self.loader;
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        return loader.slots.get(grammar).state;
    }

    pub fn setListener(self: *GrammarLibraries, listener: ?Listener) void {
        const loader = &self.loader;
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        loader.listener = listener;
    }

    pub fn storeFolder(self: *const GrammarLibraries) ?[]const u8 {
        return self.loader.folders.store;
    }

    /// `<temp root>/bbr-grammar-libraries-<euid>`.
    pub fn tempStoreFolder(self: *const GrammarLibraries) []const u8 {
        return self.loader.temp_store_folder;
    }

    /// The status message of a failed attempt, with the reason of each step that ran in lookup order.
    pub fn writeFailureMessage(self: *const GrammarLibraries, writer: *std.Io.Writer, grammar: BuiltInGrammar, failure: Failure) std.Io.Writer.Error!void {
        const name = @tagName(grammar);
        try writer.print("{s} highlighting unavailable: ", .{name});
        switch (failure.store) {
            .unpack_mismatch => try writer.writeAll("the embedded GrammarLibrary does not match its pin"),
            .missing_symbol => try writer.print("the GrammarLibrary has no tree_sitter_{s}", .{name}),
            .null_language => try writer.print("tree_sitter_{s} returned no language", .{name}),
            .abi_mismatch => try writer.writeAll("the GrammarLibrary has an unsupported Tree-sitter ABI version"),
            .no_store => try writer.writeAll("no store, because neither XDG_CACHE_HOME nor HOME is set"),
            .store_noexec, .store_io, .memory_denied, .out_of_memory, .open_failed, .temp_store_foreign => |reason| {
                try writer.print("store {s} {s}", .{ self.storeFolder() orelse "", phrase(reason) });
            },
        }
        try writer.print(" ({s})", .{@tagName(failure.store)});
        if (failure.memory) |reason| try writer.print(", memory load {s} ({s})", .{ phrase(reason), @tagName(reason) });
        if (failure.temp_store) |reason| {
            try writer.print(", temp store {s} ", .{self.tempStoreFolder()});
            switch (reason) {
                .temp_store_foreign => if (failure.foreign) |foreign| switch (foreign) {
                    .owner => |uid| try writer.print("belongs to uid {d}", .{uid}),
                    .symlink => try writer.writeAll("is a symlink"),
                    .open => try writer.writeAll("is open to other users"),
                    .root_open => try writer.writeAll("sits in a temp root that lets other users rename it"),
                } else try writer.writeAll("fails the owner check"),
                else => try writer.writeAll(phrase(reason)),
            }
            try writer.print(" ({s})", .{@tagName(reason)});
        }
    }

    /// Reads, never makes a folder.
    pub fn storeStatus(self: *const GrammarLibraries) StoreStatus {
        const path = self.loader.folders.store orelse return .no_cache_home;
        return if (self.loader.forbidsExec(path)) .forbids_exec else .usable;
    }

    /// Runs the owner check, never makes a folder. A temp root that cannot be opened reports `not_made`.
    pub fn tempStoreStatus(self: *const GrammarLibraries) std.Io.Cancelable!TempStoreStatus {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        return switch (try openTempStore(&self.loader, .inspect, &path_buffer)) {
            .open => |open| {
                open.dir.close(self.loader.io);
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
        const package = try inspectFolder(loader.io, self.diagnostic, loader.folders.package, entry, true);
        const store = try inspectFolder(loader.io, self.diagnostic, loader.folders.store, entry, false);
        var temp_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var temp_folder: ?[]const u8 = null;
        const temp: FileCheck = switch (try openTempStore(loader, .inspect, &temp_buffer)) {
            .open => |open| temp: {
                defer open.dir.close(loader.io);
                temp_folder = open.path;
                break :temp checkFile(loader.io, .{ .dir = open.dir, .path = open.path }, entry) catch |err| try unreadable(self.diagnostic, err);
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
        const folder: ?[]const u8 = if (file_state == .package) loader.folders.package else switch (store_file) {
            .unpacked, .damaged => loader.folders.store,
            .temp_unpacked, .temp_damaged => temp_folder,
            .not_unpacked => if (self.storeStatus() == .usable)
                loader.folders.store
            else if (loader.os.openMemory != null)
                null
            else switch (try self.tempStoreStatus()) {
                .usable, .not_made => self.tempStoreFolderOf(&temp_buffer),
                .forbids_exec, .foreign => null,
            },
        };
        return .{ .state = file_state, .path = if (folder) |path| try std.fs.path.join(gpa, &.{ path, entry.file_name }) else null };
    }

    /// `<temp root>/bbr-grammar-libraries-<euid>/<target_name>`, before the temp store exists.
    fn tempStoreFolderOf(self: *const GrammarLibraries, buffer: []u8) ?[]const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ self.tempStoreFolder(), self.loader.folders.target_name }) catch |err| switch (err) {
            error.NoSpaceLeft => null,
        };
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

fn inspectFolder(io: std.Io, diagnostic: diagnostics.Handle, path: ?[]const u8, entry: *const Entry, follow_symlinks: bool) std.Io.Cancelable!FileCheck {
    var dir = std.Io.Dir.cwd().openDir(io, path orelse return .missing, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => |e| return unreadable(diagnostic, e),
    };
    defer dir.close(io);
    return checkFile(io, .{ .dir = dir, .path = path.?, .follow_symlinks = follow_symlinks }, entry) catch |err| unreadable(diagnostic, err);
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
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    listener: ?Listener = null,
    slots: std.EnumArray(BuiltInGrammar, Slot) = .initFill(.{}),

    fn finish(loader: *Loader, grammar: BuiltInGrammar, result: Attempt) void {
        const slot = loader.slots.getPtr(grammar);
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        switch (result) {
            .ready => |language| {
                slot.state = .{ .ready = language };
                slot.ready.store(language, .release);
            },
            .failed => |failure| slot.state = .{ .failed = failure },
        }
        loader.changed.broadcast(loader.io);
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

const Step = union(enum) { loaded: *const c.TSLanguage, failed: FailureReason };

fn attempt(loader: *Loader, diagnostic: diagnostics.Handle, grammar: BuiltInGrammar) std.Io.Cancelable!Attempt {
    const run: Run = .{ .loader = loader, .entry = loader.table.getPtrConst(grammar), .diagnostic = diagnostic };
    var failure: Failure = .{ .store = .no_store };
    for (lookup_order) |place| {
        const step = (try run.from(place, &failure.foreign)) orelse continue;
        const reason = switch (step) {
            .loaded => |language| return .{ .ready = language },
            .failed => |reason| reason,
        };
        switch (reason) {
            .unpack_mismatch, .missing_symbol, .null_language, .abi_mismatch => return .{ .failed = .{ .store = reason } },
            else => {},
        }
        switch (place) {
            .package, .store => failure.store = reason,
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
        return .{ .failed = reason };
    }

    /// `note` for an error that can be `error.Canceled`, which ends the task instead.
    fn fail(run: Run, reason: FailureReason, phase: diagnostics.Phase, cause: anyerror, comptime source: std.builtin.SourceLocation) std.Io.Cancelable!Step {
        return switch (cause) {
            error.Canceled => error.Canceled,
            else => run.note(reason, phase, cause, source),
        };
    }

    fn openFailure(run: Run, err: OpenError) Step {
        return switch (err) {
            error.OpenFailed => run.note(.open_failed, .open, err, @src()),
            error.MemoryDenied => run.note(.memory_denied, .open, err, @src()),
            error.OutOfMemory => run.note(.out_of_memory, .open, err, @src()),
        };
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
        return switch (try run.openChecked(.{ .dir = dir, .path = path, .follow_symlinks = true }, .keep_time)) {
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
        var dir = std.Io.Dir.cwd().createDirPathOpen(io, path, .{
            .permissions = .fromMode(0o700),
            .open_options = .{ .iterate = true },
        }) catch |err| return run.fail(.store_io, .write, err, @src());
        defer dir.close(io);
        return run.fromFolder(.{ .dir = dir, .path = path });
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
        const handle = openMemory(run.loader.os.ctx, name, decoded, &diag) catch |err| return run.openFailure(err);
        return run.finishLoad(handle);
    }

    fn fromTempStore(run: Run, foreign: *?Foreign) std.Io.Cancelable!Step {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        switch (try openTempStore(run.loader, .create, &path_buffer)) {
            .open => |open| {
                defer open.dir.close(run.loader.io);
                return run.fromFolder(.{ .dir = open.dir, .path = open.path });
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

    /// Steps 2 and 3 in the store or the temp store: a good file, or an unpack and a check of the new file.
    fn fromFolder(run: Run, folder: Folder) std.Io.Cancelable!Step {
        switch (try run.openChecked(folder, .touch)) {
            .step => |step| return step,
            .missing, .damaged => {},
        }
        if (try run.unpack(folder)) |failed| return failed;
        return switch (try run.openChecked(folder, .touch)) {
            .step => |step| step,
            .missing, .damaged => run.note(.store_io, .read, error.ReadBackMismatch, @src()),
        };
    }

    const Found = union(enum) { missing, damaged, step: Step };

    /// The one path from a file to `openFile`: the pin check, the open, and `finishLoad`.
    fn openChecked(run: Run, folder: Folder, time: enum { touch, keep_time }) std.Io.Cancelable!Found {
        const io = run.loader.io;
        const entry = run.entry;
        const check = checkFile(io, folder, entry) catch |err| return .{ .step = try run.fail(.store_io, .read, err, @src()) };
        switch (check) {
            .missing => return .missing,
            .damaged => return .damaged,
            .matches => {},
        }
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}", .{ folder.path, entry.file_name }, 0) catch |err| return .{ .step = run.note(.store_io, .open, err, @src()) };
        var diag_buffer: [512]u8 = undefined;
        var diag: Diagnostic = .init(&diag_buffer);
        const handle = run.loader.os.openFile(run.loader.os.ctx, path, &diag) catch |err| return .{ .step = run.openFailure(err) };
        const step = run.finishLoad(handle);
        if (step == .loaded and time == .touch) folder.dir.setTimestamps(io, entry.file_name, .{
            .follow_symlinks = false,
            .access_timestamp = .now,
            .modify_timestamp = .now,
        }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| _ = run.diagnostic.failure(.write, .{ .zig = e }, @src()),
        };
        return .{ .step = step };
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
        try run.applyAgeRule(folder);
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

    /// Deletes, in the same folder only, each other file of this Grammar that no bbr used for
    /// 30 days and each `.partial-` file older than 1 hour.
    fn applyAgeRule(run: Run, folder: Folder) std.Io.Cancelable!void {
        const io = run.loader.io;
        const now = std.Io.Clock.real.now(io);
        var iterator = folder.dir.iterate();
        while (iterator.next(io) catch |err| return run.cleanupFailure(err)) |item| {
            const max_age = maxAge(run.entry, item.name) orelse continue;
            const stat = folder.dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch |err| {
                try run.cleanupFailure(err);
                continue;
            };
            if (stat.kind != .file or now.nanoseconds - stat.mtime.nanoseconds <= max_age.nanoseconds) continue;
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

fn maxAge(entry: *const Entry, name: []const u8) ?std.Io.Duration {
    if (std.mem.startsWith(u8, name, ".partial-")) return .fromSeconds(60 * 60);
    if (std.mem.eql(u8, name, entry.file_name) or !isFileOf(entry, name)) return null;
    return .fromSeconds(30 * 24 * 60 * 60);
}

/// `bbr-grammar-<name>-<16 hex digits>.<extension of file_name>`.
fn isFileOf(entry: *const Entry, name: []const u8) bool {
    var rest = name;
    for ([_][]const u8{ "bbr-grammar-", entry.name, "-" }) |part| {
        if (!std.mem.startsWith(u8, rest, part)) return false;
        rest = rest[part.len..];
    }
    if (rest.len < 16) return false;
    for (rest[0..16]) |char| if (!std.ascii.isDigit(char) and !(char >= 'a' and char <= 'f')) return false;
    return std.mem.eql(u8, rest[16..], std.fs.path.extension(entry.file_name));
}

const TempStore = union(enum) {
    open: struct { dir: std.Io.Dir, path: []const u8 },
    not_made,
    forbids_exec,
    foreign: Foreign,
    failed: anyerror,
};

/// The six steps of the M33 SPEC section "Temp store". `inspect` makes no folder.
/// Nothing reads or changes a folder that fails the check.
fn openTempStore(loader: *const Loader, purpose: enum { create, inspect }, path_buffer: []u8) std.Io.Cancelable!TempStore {
    const io = loader.io;
    var root = std.Io.Dir.cwd().openDir(io, loader.folders.temp_root, .{}) catch |err| return failedTempStore(err);
    defer root.close(io);
    const root_owner = os.owner(root.handle) catch |err| return failedTempStore(err);
    if (root_owner.uid != loader.os.euid and root_owner.uid != 0) return .{ .foreign = .root_open };
    if (root_owner.mode & 0o022 != 0 and root_owner.mode & 0o1000 == 0) return .{ .foreign = .root_open };
    var name_buffer: [64]u8 = undefined;
    const user = std.fmt.bufPrint(&name_buffer, user_folder, .{loader.os.euid}) catch |err| switch (err) {
        error.NoSpaceLeft => unreachable,
    };
    const user_store = try openPrivate(loader, root, user, purpose == .create);
    const user_dir = switch (user_store) {
        .open => |open| open.dir,
        else => return user_store,
    };
    defer user_dir.close(io);
    const target_store = try openPrivate(loader, user_dir, loader.folders.target_name, purpose == .create);
    const target_dir = switch (target_store) {
        .open => |open| open.dir,
        else => return target_store,
    };
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = root.realPath(io, &root_buffer) catch |err| return closeTempStore(io, target_dir, try failedTempStore(err));
    const path = std.fmt.bufPrint(path_buffer, "{s}/{s}/{s}", .{ root_buffer[0..root_len], user, loader.folders.target_name }) catch |err| return closeTempStore(io, target_dir, .{ .failed = err });
    if (loader.forbidsExec(path)) return closeTempStore(io, target_dir, .forbids_exec);
    return .{ .open = .{ .dir = target_dir, .path = path } };
}

/// Opens `name` in `parent` as a folder that belongs to the user and gives no access to others.
fn openPrivate(loader: *const Loader, parent: std.Io.Dir, name: []const u8, create: bool) std.Io.Cancelable!TempStore {
    const io = loader.io;
    if (create) parent.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return failedTempStore(e),
    };
    const dir = parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
        error.SymLinkLoop => return .{ .foreign = .symlink },
        // macOS gives ENOTDIR, not ELOOP, for O_NOFOLLOW | O_DIRECTORY on a symlink.
        error.NotDir => {
            const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |e| return failedTempStore(e);
            return if (stat.kind == .sym_link) .{ .foreign = .symlink } else failedTempStore(err);
        },
        error.FileNotFound => return if (create) failedTempStore(err) else .not_made,
        else => |e| return failedTempStore(e),
    };
    const found = os.owner(dir.handle) catch |err| return closeTempStore(io, dir, .{ .failed = err });
    if (found.uid != loader.os.euid) return closeTempStore(io, dir, .{ .foreign = .{ .owner = found.uid } });
    if (found.mode & 0o077 != 0) return closeTempStore(io, dir, .{ .foreign = .open });
    return .{ .open = .{ .dir = dir, .path = "" } };
}

fn failedTempStore(err: anyerror) std.Io.Cancelable!TempStore {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => .{ .failed = err },
    };
}

fn closeTempStore(io: std.Io, dir: std.Io.Dir, result: TempStore) TempStore {
    dir.close(io);
    return result;
}

/// `bbr-grammar-libraries-<euid>`, the folder of the user in the temp root.
const user_folder = "bbr-grammar-libraries-{d}";

const testing = std.testing;
const fixture_options = @import("grammar_library_fixture");
const xz_stored_stream = @import("xz_stored_stream.zig");

test {
    _ = @import("grammar_library_os.zig");
}

const test_target = "test-target";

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

    const Memory = enum { none, file, deny, out_of_memory, fail, memfd_eacces };
    const Opened = struct { path: []u8, sha256: [32]u8 };

    fn loaderOs(self: *Counting) LoaderOs {
        return .{
            .ctx = self,
            .euid = self.euid,
            .openFile = openFile,
            .openMemory = if (self.memory == .none) null else openMemory,
            .lookup = lookup,
            .forbidsExec = forbidsExec,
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

    fn record(self: *Counting, list: *std.ArrayList(Opened), path: []const u8, bytes: []const u8) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        const owned = testing.allocator.dupe(u8, path) catch |err| panicOn(err);
        list.append(testing.allocator, .{ .path = owned, .sha256 = testSha256(bytes) }) catch |err| panicOn(err);
    }

    fn openFile(ctx: *anyopaque, path: [:0]const u8, diag: *Diagnostic) OpenError!*anyopaque {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const bytes = std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 30)) catch |err| panicOn(err);
        defer testing.allocator.free(bytes);
        self.record(&self.files, path, bytes);
        if (self.fail_file_opens) {
            diag.set("injected openFile failure");
            return error.OpenFailed;
        }
        return native().openFile(native().ctx, path, diag);
    }

    fn openMemory(ctx: *anyopaque, name: [:0]const u8, bytes: []const u8, diag: *Diagnostic) OpenError!*anyopaque {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.record(&self.memories, name, bytes);
        switch (self.memory) {
            .none => unreachable,
            .deny => {
                diag.set("ACCES");
                return error.MemoryDenied;
            },
            .out_of_memory => return error.OutOfMemory,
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
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.exec_checks.append(testing.allocator, testing.allocator.dupe(u8, dir_path) catch |err| panicOn(err)) catch |err| panicOn(err);
        for (self.noexec) |prefix| if (prefix) |value| if (std.mem.startsWith(u8, dir_path, value)) return true;
        return false;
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
    temp_root: []const u8,
    fixture: Fixture,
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
        self.store = try std.fs.path.join(a, &.{ self.root, "cache", "bbr", "grammar-libraries", test_target });
        self.temp_root = setup.temp_root orelse try std.fs.path.join(a, &.{ self.root, "temp" });
        try self.tmp.dir.createDir(testing.io, "package", .default_dir);
        try self.tmp.dir.createDir(testing.io, "temp", .default_dir);
        try self.tmp.dir.createDir(testing.io, "memory", .default_dir);
        self.fixture = try Fixture.init();
        errdefer self.fixture.deinit();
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
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn path(self: *Harness, parts: []const []const u8) []const u8 {
        return std.fs.path.join(self.arena.allocator(), parts) catch |err| panicOn(err);
    }

    fn storeFile(self: *Harness, grammar: BuiltInGrammar) []const u8 {
        return self.path(&.{ self.store, self.fixture.table.get(grammar).file_name });
    }

    fn packageFile(self: *Harness, grammar: BuiltInGrammar) []const u8 {
        return self.path(&.{ self.package, self.fixture.table.get(grammar).file_name });
    }

    fn userFolder(self: *Harness) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{s}/" ++ user_folder, .{ self.temp_root, self.counting.euid }) catch |err| panicOn(err);
    }

    fn tempFile(self: *Harness, grammar: BuiltInGrammar) []const u8 {
        return self.path(&.{ self.userFolder(), test_target, self.fixture.table.get(grammar).file_name });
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

/// Replaces the file with a rename. A write in place would change the pages of a loaded
/// GrammarLibrary, and glibc reads them in each later `dlopen`.
fn writePath(path: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(testing.io, parent);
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

fn setAge(path: []const u8, age: std.Io.Duration) !void {
    const now = std.Io.Clock.real.now(testing.io);
    try std.Io.Dir.cwd().setTimestamps(testing.io, path, .{
        .follow_symlinks = false,
        .modify_timestamp = .{ .new = .{ .nanoseconds = now.nanoseconds - age.nanoseconds } },
    });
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
        .failed => |failure| try testing.expectEqualDeep(expected, failure),
        else => {
            std.debug.print("expected failed {any}, found {any}\n", .{ expected, actual });
            return error.TestExpectedEqual;
        },
    }
}

fn days(count: i64) std.Io.Duration {
    return .fromSeconds(count * 24 * 60 * 60);
}

test "M33 loader an empty store gets the file with mode 0600 in folders with mode 0700, and the state becomes ready" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try testing.expectEqual(null, h.libraries.request(.javascript, .open));
    try expectReady(h.libraries.wait(.javascript));
    try testing.expect(h.libraries.request(.javascript, .passive) != null);
    const bytes = try readPath(h.storeFile(.javascript));
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, h.fixture.library, bytes);
    try testing.expectEqual(0o600, try mode(h.storeFile(.javascript)));
    try testing.expectEqual(0o700, try mode(h.store));
    try testing.expectEqual(0o700, try mode(std.fs.path.dirname(h.store).?));
    try testing.expectEqual(1, h.counting.files.items.len);
    try testing.expectEqualStrings(h.storeFile(.javascript), h.counting.files.items[0].path);
    try h.expectAllPinned();
    try testing.expectEqual(1, try entryCount(h.store));
}

test "M33 loader a damaged store file is replaced and never opened" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try writePath(h.storeFile(.javascript), h.damaged());
    try expectReady(h.libraries.wait(.javascript));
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
    try expectReady(h.libraries.wait(.javascript));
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
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(1, h.counting.files.items.len);
    try testing.expectEqualStrings(h.packageFile(.javascript), h.counting.files.items[0].path);
    try testing.expect(!exists(h.store));
}

test "M33 loader the age rule deletes another digest after 30 days and a partial file after 1 hour" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const old_digest = h.path(&.{ h.store, "bbr-grammar-javascript-00000000000000aa." ++ library_extension });
    const recent_digest = h.path(&.{ h.store, "bbr-grammar-javascript-00000000000000bb." ++ library_extension });
    const other_grammar = h.path(&.{ h.store, "bbr-grammar-css-00000000000000aa." ++ library_extension });
    const old_partial = h.path(&.{ h.store, ".partial-bbr-grammar-css-00000000000000aa." ++ library_extension ++ "-0123456789abcdef" });
    const new_partial = h.path(&.{ h.store, ".partial-bbr-grammar-css-00000000000000aa." ++ library_extension ++ "-fedcba9876543210" });
    for ([_][]const u8{ old_digest, recent_digest, other_grammar, old_partial, new_partial }) |path| try writePath(path, "old");
    try setAge(old_digest, days(31));
    try setAge(recent_digest, days(29));
    try setAge(other_grammar, days(31));
    try setAge(old_partial, .fromSeconds(2 * 60 * 60));
    try setAge(new_partial, .fromSeconds(60));
    try expectReady(h.libraries.wait(.javascript));
    try testing.expect(!exists(old_digest));
    try testing.expect(exists(recent_digest));
    try testing.expect(exists(other_grammar));
    try testing.expect(!exists(old_partial));
    try testing.expect(exists(new_partial));
}

test "M33 loader without a Memory load, a cache home, or a package file fails, and only an open request retries" {
    const h = try Harness.create(.{ .package = false, .store = false, .memory = .none });
    defer h.destroy();
    const expected: Failure = .{ .store = .no_store, .temp_store = .store_noexec };
    try expectFailed(expected, h.libraries.wait(.javascript));
    try testing.expectEqual(1, h.counting.checksUnder(h.temp_root));
    try testing.expectEqual(null, h.libraries.request(.javascript, .passive));
    try expectFailed(expected, h.libraries.state(.javascript));
    try testing.expectEqual(1, h.counting.checksUnder(h.temp_root));
    try testing.expectEqual(null, h.libraries.request(.javascript, .open));
    try expectFailed(expected, h.libraries.wait(.javascript));
    try testing.expectEqual(2, h.counting.checksUnder(h.temp_root));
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
    const path = h.path(&.{ h.store, file_name });
    for (0..10_000) |_| {
        if (try hasPartial(h.store) or exists(path)) break;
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
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(1, h.counting.checksUnder(h.store));
    try testing.expectEqual(1, h.counting.files.items.len);
}

const Events = struct {
    mutex: std.Io.Mutex = .init,
    outcomes: [4]?Outcome = @splat(null),
    count: usize = 0,

    fn listener(self: *Events) Listener {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, grammar: BuiltInGrammar, outcome: Outcome) void {
        const self: *Events = @ptrCast(@alignCast(ctx));
        _ = grammar;
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.outcomes[self.count] = outcome;
        self.count += 1;
    }
};

test "M33 loader the listener gets the readiness event of each attempt, and none after its removal" {
    const h = try Harness.create(.{ .memory = .none });
    defer h.destroy();
    var events: Events = .{};
    h.libraries.setListener(events.listener());
    try expectReady(h.libraries.wait(.javascript));
    try expectFailed(.{ .store = .unpack_mismatch }, h.libraries.wait(.css));
    h.libraries.setListener(null);
    _ = h.libraries.wait(.typescript);
    try testing.expectEqual(2, events.count);
    try testing.expect(events.outcomes[0].? == .ready);
    try testing.expectEqualDeep(Outcome{ .failed = .{ .store = .unpack_mismatch } }, events.outcomes[1].?);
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
    try expectReady(h.libraries.wait(.javascript));
    var dir = try log_home.dir.openDir(testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    const bytes = try dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "operation=grammar") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "error=StoreForbidsExec") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, h.root) == null);
}

test "M33 loader a store that forbids executable files gets no file, and the Memory load runs once with the pinned bytes" {
    const h = try Harness.create(.{ .store_noexec = true });
    defer h.destroy();
    try expectReady(h.libraries.wait(.javascript));
    try testing.expect(!exists(h.store));
    try testing.expectEqual(1, h.counting.memories.items.len);
    try testing.expectEqual(0, h.counting.files.items.len);
    try h.expectAllPinned();
}

test "M33 loader without a cache home the Memory load runs once" {
    const h = try Harness.create(.{ .store = false });
    defer h.destroy();
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(1, h.counting.memories.items.len);
    try h.expectAllPinned();
}

test "M33 loader a store file that fails its open falls back to the Memory load and stays" {
    const h = try Harness.create(.{ .fail_file_opens = true });
    defer h.destroy();
    try writePath(h.storeFile(.javascript), h.fixture.library);
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(1, h.counting.files.items.len);
    try testing.expectEqual(1, h.counting.memories.items.len);
    try testing.expect(exists(h.storeFile(.javascript)));
    try h.expectAllPinned();
}

test "M33 loader without a Memory load a store that forbids executable files fails with no file written" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true });
    defer h.destroy();
    try expectFailed(.{ .store = .store_noexec, .temp_store = .store_noexec }, h.libraries.wait(.javascript));
    try testing.expect(!exists(h.store));
    try testing.expectEqual(0, try entryCount(h.path(&.{ h.userFolder(), test_target })));
}

test "M33 loader without a Memory load and a cache home the attempt fails with no_store" {
    const h = try Harness.create(.{ .memory = .none, .store = false });
    defer h.destroy();
    try expectFailed(.{ .store = .no_store, .temp_store = .store_noexec }, h.libraries.wait(.javascript));
}

test "M33 loader a denied Memory load goes on to the temp store" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true });
    defer h.destroy();
    try expectFailed(.{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .store_noexec }, h.libraries.wait(.javascript));
    try testing.expectEqual(1, h.counting.memories.items.len);
}

test "M33 loader an unpack_mismatch ends the attempt before the Memory load and the temp store" {
    const h = try Harness.create(.{ .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectFailed(.{ .store = .unpack_mismatch }, h.libraries.wait(.css));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqual(0, h.counting.checksUnder(h.temp_root));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader an unpack_mismatch in the store ends the attempt" {
    const h = try Harness.create(.{ .temp_noexec = false });
    defer h.destroy();
    try expectFailed(.{ .store = .unpack_mismatch }, h.libraries.wait(.css));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqual(0, h.counting.files.items.len);
    try testing.expect(!exists(h.storeFile(.css)));
}

test "M33 loader a Memory load out of memory ends the attempt before the temp store" {
    const h = try Harness.create(.{ .memory = .out_of_memory, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectFailed(.{ .store = .store_noexec, .memory = .out_of_memory }, h.libraries.wait(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader a memfd_create that returns EACCES runs once and gives memory_denied" {
    const h = try Harness.create(.{ .memory = .memfd_eacces, .store_noexec = true });
    defer h.destroy();
    EaccesMemfd.calls.store(0, .monotonic);
    try expectFailed(.{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .store_noexec }, h.libraries.wait(.javascript));
    try testing.expectEqual(1, EaccesMemfd.calls.load(.monotonic));
}

test "M33 loader a store file without tree_sitter_<name> gives missing_symbol and no Memory load" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try writePath(h.storeFile(.typescript), h.fixture.library);
    try expectFailed(.{ .store = .missing_symbol }, h.libraries.wait(.typescript));
    try testing.expectEqual(0, h.counting.memories.items.len);
    try testing.expectEqual(1, h.counting.files.items.len);
}

test "M33 loader a Memory load that succeeds makes no temp store folder" {
    const h = try Harness.create(.{ .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader without a Memory load the temp store gets the file with folder modes 0700 and file mode 0600" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(0o700, try mode(h.userFolder()));
    try testing.expectEqual(0o700, try mode(h.path(&.{ h.userFolder(), test_target })));
    try testing.expectEqual(0o600, try mode(h.tempFile(.javascript)));
    try testing.expect(!exists(h.store));
    try h.expectAllPinned();
    try testing.expectEqual(1, h.counting.files.items.len);
}

test "M33 loader a denied Memory load unpacks into the temp store" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(h.libraries.wait(.javascript));
    try testing.expect(exists(h.tempFile(.javascript)));
    try h.expectAllPinned();
}

test "M33 loader a second GrammarLibraries with the same temp root loads with no decode and no write" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try expectReady(h.libraries.wait(.javascript));
    const before = try std.Io.Dir.cwd().statFile(testing.io, h.tempFile(.javascript), .{});
    var counting: Counting = .{ .euid = h.counting.euid, .memory = .none, .memory_dir = h.counting.memory_dir, .noexec = h.counting.noexec };
    defer counting.deinit();
    var second: GrammarLibraries = try .init(testing.allocator, testing.io, &h.fixture.table, counting.loaderOs(), h.libraries.loader.folders, .{});
    defer second.deinit();
    try expectReady(second.wait(.javascript));
    const after = try std.Io.Dir.cwd().statFile(testing.io, h.tempFile(.javascript), .{});
    try testing.expectEqual(before.inode, after.inode);
    try testing.expectEqual(1, counting.files.items.len);
    try testing.expectEqual(1, try entryCount(h.path(&.{ h.userFolder(), test_target })));
}

test "M33 loader a temp store folder of another owner gives temp_store_foreign with .owner and stays as it was" {
    var random: [4]u8 = undefined;
    testing.io.random(&random);
    const euid: std.posix.uid_t = 2_000_000_000 + std.mem.readInt(u32, &random, .little) % 100_000_000;
    var buffer: [64]u8 = undefined;
    const folder = try std.fmt.bufPrint(&buffer, "/tmp/" ++ user_folder, .{euid});
    try std.Io.Dir.cwd().createDir(testing.io, folder, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(testing.io, folder) catch {};
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false, .euid = euid, .temp_root = "/tmp" });
    defer h.destroy();
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .{ .owner = std.c.geteuid() } }, h.libraries.wait(.javascript));
    try testing.expectEqual(0, try entryCount(folder));
    try testing.expectEqual(0o700, try mode(folder));
    try testing.expectEqual(0, h.counting.files.items.len);
}

test "M33 loader a temp store folder open to other users gives temp_store_foreign with .open and stays as it was" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try std.Io.Dir.cwd().createDir(testing.io, h.userFolder(), .default_dir);
    try setMode(h.userFolder(), 0o755);
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .open }, h.libraries.wait(.javascript));
    try testing.expectEqual(0o755, try mode(h.userFolder()));
    try testing.expectEqual(0, try entryCount(h.userFolder()));
}

test "M33 loader a temp store folder that is a symlink gives temp_store_foreign with .symlink" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    const target = h.path(&.{ h.root, "link-target" });
    try std.Io.Dir.cwd().createDir(testing.io, target, .fromMode(0o700));
    try std.Io.Dir.cwd().symLink(testing.io, target, h.userFolder(), .{ .is_directory = true });
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .symlink }, h.libraries.wait(.javascript));
    try testing.expectEqual(0, try entryCount(target));
}

test "M33 loader a temp root that others can write without a sticky bit gives temp_store_foreign with .root_open" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try setMode(h.temp_root, 0o777);
    try expectFailed(.{ .store = .store_noexec, .temp_store = .temp_store_foreign, .foreign = .root_open }, h.libraries.wait(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
}

test "M33 loader a temp root that cannot be written gives store_io" {
    // Root writes into a folder with mode 0555.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    try setMode(h.temp_root, 0o555);
    defer setMode(h.temp_root, 0o755) catch {};
    try expectFailed(.{ .store = .store_noexec, .temp_store = .store_io }, h.libraries.wait(.javascript));
}

test "M33 loader the age rule deletes an old file of another digest in the temp store" {
    const h = try Harness.create(.{ .memory = .none, .store_noexec = true, .temp_noexec = false });
    defer h.destroy();
    const old = h.path(&.{ h.userFolder(), test_target, "bbr-grammar-javascript-00000000000000aa." ++ library_extension });
    try std.Io.Dir.cwd().createDir(testing.io, h.userFolder(), .fromMode(0o700));
    try std.Io.Dir.cwd().createDir(testing.io, std.fs.path.dirname(old).?, .fromMode(0o700));
    try writePath(old, "old");
    try setAge(old, days(31));
    try expectReady(h.libraries.wait(.javascript));
    try testing.expect(!exists(old));
}

test "M33 loader when every step fails one status message names the store, the Memory load, and the temp store" {
    const h = try Harness.create(.{ .memory = .deny, .store_noexec = true });
    defer h.destroy();
    const failure = h.libraries.wait(.javascript).failed;
    var message: std.Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try h.libraries.writeFailureMessage(&message.writer, .javascript, failure);
    const expected = try std.fmt.allocPrint(testing.allocator, "javascript highlighting unavailable: store {s} forbids executable files (store_noexec), memory load denied (memory_denied), temp store {s} forbids executable files (store_noexec)", .{ h.store, h.userFolder() });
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
    }, .{});
    defer libraries.deinit();
    var message: std.Io.Writer.Allocating = .init(testing.allocator);
    defer message.deinit();
    try libraries.writeFailureMessage(&message.writer, .sql, failure);
    try testing.expectEqualStrings(expected, message.written());
}

test "M33 loader the status message names each step that ran in lookup order" {
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64 forbids executable files (store_noexec), memory load denied (memory_denied), temp store /tmp/bbr-grammar-libraries-1000 belongs to uid 1001 (temp_store_foreign)",
        .{ .store = .store_noexec, .memory = .memory_denied, .temp_store = .temp_store_foreign, .foreign = .{ .owner = 1001 } },
    );
    try expectMessage(
        "sql highlighting unavailable: no store, because neither XDG_CACHE_HOME nor HOME is set (no_store), temp store /tmp/bbr-grammar-libraries-1000 is a symlink (temp_store_foreign)",
        .{ .store = .no_store, .temp_store = .temp_store_foreign, .foreign = .symlink },
    );
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64 cannot be written or read (store_io), memory load failed to load the GrammarLibrary (open_failed), temp store /tmp/bbr-grammar-libraries-1000 is open to other users (temp_store_foreign)",
        .{ .store = .store_io, .memory = .open_failed, .temp_store = .temp_store_foreign, .foreign = .open },
    );
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64 failed to load the GrammarLibrary (open_failed), temp store /tmp/bbr-grammar-libraries-1000 sits in a temp root that lets other users rename it (temp_store_foreign)",
        .{ .store = .open_failed, .temp_store = .temp_store_foreign, .foreign = .root_open },
    );
    try expectMessage("sql highlighting unavailable: the embedded GrammarLibrary does not match its pin (unpack_mismatch)", .{ .store = .unpack_mismatch });
    try expectMessage("sql highlighting unavailable: the GrammarLibrary has no tree_sitter_sql (missing_symbol)", .{ .store = .missing_symbol });
    try expectMessage("sql highlighting unavailable: tree_sitter_sql returned no language (null_language)", .{ .store = .null_language });
    try expectMessage("sql highlighting unavailable: the GrammarLibrary has an unsupported Tree-sitter ABI version (abi_mismatch)", .{ .store = .abi_mismatch });
    try expectMessage(
        "sql highlighting unavailable: store /home/u/.cache/bbr/grammar-libraries/linux-x86_64 forbids executable files (store_noexec), memory load ran out of memory (out_of_memory)",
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
    try expectReady(h.libraries.wait(.javascript));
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
    try testing.expectEqual(StoreStatus.forbids_exec, h.libraries.storeStatus());
    try testing.expectEqual(TempStoreStatus.not_made, try h.libraries.tempStoreStatus());
    try expectFileStatus(h, .{ .store = .not_unpacked }, h.tempFile(.javascript));
    try testing.expectEqual(0, try entryCount(h.temp_root));
    try expectReady(h.libraries.wait(.javascript));
    try testing.expectEqual(TempStoreStatus.usable, try h.libraries.tempStoreStatus());
    try expectFileStatus(h, .{ .store = .temp_unpacked }, h.tempFile(.javascript));
    try writePath(h.tempFile(.javascript), h.damaged());
    try expectFileStatus(h, .{ .store = .temp_damaged }, h.tempFile(.javascript));
}

test "M33 loader status reports the store line" {
    const usable = try Harness.create(.{});
    defer usable.destroy();
    try testing.expectEqual(StoreStatus.usable, usable.libraries.storeStatus());
    try testing.expect(!exists(usable.store));
    const no_cache_home = try Harness.create(.{ .store = false });
    defer no_cache_home.destroy();
    try testing.expectEqual(StoreStatus.no_cache_home, no_cache_home.libraries.storeStatus());
    const noexec = try Harness.create(.{ .store_noexec = true });
    defer noexec.destroy();
    try testing.expectEqual(StoreStatus.forbids_exec, noexec.libraries.storeStatus());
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
    for ([_]StoreStatus{ .usable, .no_cache_home, .forbids_exec }, [_][]const u8{ "usable", "no cache home", "forbids executable files" }) |status, expected| try testing.expectEqualStrings(expected, status.label());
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
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var table: Table = undefined;
    var libraries: GrammarLibraries = try .init(testing.allocator, testing.io, &table, native(), .{ .package = null, .store = null, .temp_root = root, .target_name = test_target }, .{});
    defer libraries.deinit();
    const user = libraries.tempStoreFolder();
    const target = try std.fs.path.join(testing.allocator, &.{ user, test_target });
    defer testing.allocator.free(target);
    try std.Io.Dir.cwd().createDir(testing.io, user, .fromMode(0o700));
    try std.Io.Dir.cwd().createDir(testing.io, target, .fromMode(0o700));
    try testing.expectEqual(TempStoreStatus.usable, try libraries.tempStoreStatus());
    const moved = try std.fs.path.join(testing.allocator, &.{ root, "moved" });
    defer testing.allocator.free(moved);
    try std.Io.Dir.cwd().rename(user, std.Io.Dir.cwd(), moved, testing.io);
    try std.Io.Dir.cwd().symLink(testing.io, moved, user, .{ .is_directory = true });
    try testing.expectEqualDeep(TempStoreStatus{ .foreign = .symlink }, try libraries.tempStoreStatus());
}
