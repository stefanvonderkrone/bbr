const std = @import("std");
const version_identity = @import("build/version.zig");
const tree_sitter_manifest = @import("vendors/tree-sitter/manifest.zig.zon");

/// How the executable gets the parser of each BuiltInGrammar. ADR-0020 describes `embedded`.
const GrammarDelivery = enum {
    /// Every parser is in the executable, as in M27.
    linked,
    /// The executable embeds each GrammarLibrary compressed and loads it with `dlopen`.
    embedded,
};

/// The SHA-256 of the stream of tests/fixtures/xz_pack_input.bin. Equal on every host, also to `xz` 5.8.4.
const xz_pack_fixture_sha256 = "a75381698afb542a4577d81c4245c28039be6f97a8efd5859aedf129cb5a4976";

pub fn build(b: *std.Build) void {
    var target = b.standardTargetOptions(.{});
    const requested_cpu = target.query.cpu_model;
    // Without -Dcpu, Zig targets the CPU of the build machine, and a release binary from a
    // newer CI runner can stop with an illegal instruction on an older CPU of its target.
    if (requested_cpu == .determined_by_arch_os) {
        target.query.cpu_model = .baseline;
        target = b.resolveTargetQuery(target.query);
    }
    if (target.query.os_tag == null and
        target.query.os_version_min == null and
        target.result.os.tag == .macos and
        target.result.os.version_range.semver.min.major >= 26)
    {
        // Zig 0.16 cannot build its bundled libc++ for a macOS 26 minimum.
        target.query.os_tag = .macos;
        target.query.os_version_min = .{ .semver = .{ .major = 15, .minor = 0, .patch = 0 } };
        target = b.resolveTargetQuery(target.query);
    }
    const macos_sdk = if (target.query.os_tag == .macos and b.graph.host.result.os.tag == .macos)
        std.mem.trimEnd(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), "\r\n")
    else
        null;
    const optimize = b.standardOptimizeOption(.{});
    const grammar_delivery = b.option(
        GrammarDelivery,
        "grammar-delivery",
        "embedded embeds compressed GrammarLibraries, the default for macOS and Linux with a dynamic glibc. linked links every parser, the default for every other target.",
    ) orelse if (supportsGrammarLibraries(target.result)) GrammarDelivery.embedded else .linked;
    const install_grammar_libraries = b.option(bool, "install-grammar-libraries", "Install each GrammarLibrary into lib/bbr/grammar-libraries/<target>/ (needs -Dgrammar-delivery=embedded)") orelse false;
    if (grammar_delivery == .embedded and !supportsGrammarLibraries(target.result)) std.process.fatal(
        "-Dgrammar-delivery=embedded needs a macOS target or a Linux target with a dynamic glibc, not {s}-{s}-{s}. Use -Dgrammar-delivery=linked.",
        .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag), @tagName(target.result.abi) },
    );
    if (install_grammar_libraries and grammar_delivery != .embedded) std.process.fatal("-Dinstall-grammar-libraries=true needs -Dgrammar-delivery=embedded.", .{});
    const version = resolveVersion(b);
    const version_line = b.fmt("bbr {s}\n", .{version});
    // tests/version_identity_test.sh reads this file instead of compiling bbr for each scenario.
    const version_file = b.addWriteFiles().add("version", version_line);
    b.step("version", "Install the resolved version line as zig-out/version").dependOn(&b.addInstallFile(version_file, "version").step);
    const test_step = b.step("test", "Run tests");
    const facts = b.addExecutable(.{
        .name = "zig_facts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zig_facts.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    test_step.dependOn(&facts.step);
    const install_facts = b.addInstallArtifact(facts, .{});
    b.step("zig-facts", "Install the host Zig syntax facts tool").dependOn(&install_facts.step);

    // The network-free core, exposed as the `bbr` module (no TUI deps → testable).
    const mod = b.addModule("bbr", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const zf = b.dependency("zf", .{ .target = target, .optimize = optimize });

    // No step of `zig build test` depends on these tools, so the test step compiles no liblzma file.
    const pack_tools: PackTools = .{ .xz_pack = addXzPack(b), .pack = addPackTool(b) };
    const grammar_libraries: ?GrammarLibraries = if (supportsGrammarLibraries(target.result))
        addGrammarLibraries(b, pack_tools, target, optimize, install_grammar_libraries)
    else
        null;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const bbr: Bbr = .{
        .core = mod,
        .vaxis = vaxis.module("vaxis"),
        .zf = zf.module("zf"),
        .build_options = build_options,
        .target = target,
        .optimize = optimize,
        .macos_sdk = macos_sdk,
        .grammar_libraries = if (grammar_libraries) |libraries| libraries.module else null,
    };
    const exe = bbr.executable(b, grammar_delivery);
    b.installArtifact(exe);
    // Every test builds bbr `linked`, so `-Dgrammar-delivery` reaches no test and the test step runs no pack step.
    const test_exe = if (grammar_delivery == .linked) exe else bbr.executable(b, .linked);
    // The release workflow runs the test step before the release build, so this also stops a release.
    if (exe.root_module.resolved_target.?.query.isNativeCpu() and requested_cpu != .native) test_step.dependOn(&b.addFail(
        "bbr targets the CPU of the build machine, so a release binary can fail on an older CPU of its target. Resolve the target with .cpu_model = .baseline in build.zig, or pass -Dcpu=native on purpose.",
    ).step);

    if (grammar_delivery == .embedded) {
        if (grammar_libraries.?.installable) |libraries| b.getInstallStep().dependOn(&b.addInstallDirectory(.{
            .source_dir = libraries,
            .install_dir = .lib,
            .install_subdir = b.fmt("bbr/grammar-libraries/{s}", .{targetName(b, target.result)}),
        }).step);
    }
    const grammar_libraries_step = b.step("test-grammar-libraries", "Build, compress, and check the GrammarLibraries of the target, and check the pinned xz encoder");
    if (grammar_libraries) |libraries| {
        grammar_libraries_step.dependOn(&libraries.pack.step);
        const table_mod = b.createModule(.{
            .root_source_file = b.path("src/highlight/grammar_library_table.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bbr", .module = mod },
                .{ .name = "grammar_libraries", .module = libraries.module },
            },
        });
        table_mod.addAnonymousImport("builtin_grammar_manifest", .{ .root_source_file = b.path("vendors/tree-sitter/manifest.zig.zon") });
        const embedded_options = b.addOptions();
        embedded_options.addOption(GrammarDelivery, "delivery", .embedded);
        table_mod.addOptions("grammar_delivery", embedded_options);
        const table_tests = b.addTest(.{ .name = "grammar-library-table-tests", .root_module = table_mod, .filters = &.{"M33 table"} });
        // A cross target compiles the table and the mapping but cannot run them.
        const host = b.graph.host.result;
        const runs_here = host.os.tag == target.result.os.tag and host.cpu.arch == target.result.cpu.arch;
        grammar_libraries_step.dependOn(if (runs_here) &b.addRunArtifact(table_tests).step else &table_tests.step);
    } else {
        grammar_libraries_step.dependOn(&b.addFail("test-grammar-libraries needs a macOS target or a Linux target with a dynamic glibc.").step);
    }
    const fixture_pack = b.addRunArtifact(pack_tools.xz_pack);
    fixture_pack.addFileArg(b.path("tests/fixtures/xz_pack_input.bin"));
    _ = fixture_pack.addOutputFileArg("xz_pack_input.bin.xz");
    fixture_pack.addArg(xz_pack_fixture_sha256);
    grammar_libraries_step.dependOn(&fixture_pack.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run bbr");
    run_step.dependOn(&run_cmd.step);

    const source_tree = sourceTreeDigest(b);
    addNotices(b, test_step, source_tree, target, optimize);

    const bench_optimize: std.builtin.OptimizeMode = if (optimize == .Debug) .ReleaseFast else optimize;
    const bench_core_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = bench_optimize,
    });
    const bench_tui_mod = b.createModule(.{
        .root_source_file = b.path("src/tui/benchmark.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "bbr", .module = bench_core_mod },
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
        },
    });
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark/main.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "bbr", .module = bench_core_mod },
            .{ .name = "benchmark_tui", .module = bench_tui_mod },
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
        },
    });
    const bench_highlight_mod = b.createModule(.{
        .root_source_file = b.path("src/highlight/tree_sitter_highlighter.zig"),
        .target = target,
        .optimize = bench_optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "bbr", .module = bench_core_mod }},
    });
    addTreeSitter(b, bench_highlight_mod, .linked);
    addRe2(b, bench_highlight_mod, target, macos_sdk);
    bench_mod.addImport("benchmark_highlight", bench_highlight_mod);
    const benchmarks_step = b.step("build-benchmarks", "Compile and link every benchmark executable, and check the exit code of bbr-file-cache-bench");
    const bench_exe = addBenchmark(b, test_step, benchmarks_step, "bbr-bench", bench_mod);
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    // A Debug install skips the ReleaseFast benchmark. `zig build bench` and release builds install it.
    if (optimize != .Debug) b.getInstallStep().dependOn(&install_bench.step);
    const run_bench = b.addRunArtifact(bench_exe);
    if (b.args) |args| run_bench.addArgs(args);
    const bench_step = b.step("bench", "Run deterministic ReleaseFast benchmarks");
    bench_step.dependOn(&install_bench.step);
    bench_step.dependOn(&run_bench.step);

    const capture_dump_mod = b.createModule(.{
        .root_source_file = b.path("src/highlight/capture_dump.zig"),
        .target = target,
        .optimize = bench_optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "bbr", .module = bench_core_mod }},
    });
    addTreeSitter(b, capture_dump_mod, .linked);
    addRe2(b, capture_dump_mod, target, macos_sdk);
    const capture_dump = addBenchmark(b, test_step, benchmarks_step, "bbr-capture-dump", capture_dump_mod);
    const run_capture_dump = b.addRunArtifact(capture_dump);
    if (b.args) |args| run_capture_dump.addArgs(args);
    const capture_dump_step = b.step("capture-dump", "Print the bbr Capture roles of Files for a comparison with Neovim");
    capture_dump_step.dependOn(&run_capture_dump.step);

    const delivery_tests = b.addSystemCommand(&.{"python3"});
    useZigFacts(b, delivery_tests, install_facts);
    delivery_tests.addFileArg(b.path("tools/check_grammar_library_delivery_test.py"));
    delivery_tests.setCwd(b.path("."));
    expectSuccess(delivery_tests, source_tree);
    test_step.dependOn(&delivery_tests.step);
    grammar_libraries_step.dependOn(&delivery_tests.step);
    if (grammar_libraries) |libraries| {
        const embedded_dump_mod = b.createModule(.{
            .root_source_file = b.path("src/highlight/capture_dump.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "bbr", .module = mod },
                .{ .name = "grammar_libraries", .module = libraries.module },
            },
        });
        addTreeSitter(b, embedded_dump_mod, .embedded);
        addRe2(b, embedded_dump_mod, target, macos_sdk);
        const embedded_dump = b.addExecutable(.{ .name = "bbr-embedded-capture-dump", .root_module = embedded_dump_mod });
        const embedded_exe = if (grammar_delivery == .embedded) exe else bbr.executable(b, .embedded);
        grammar_libraries_step.dependOn(&embedded_dump.step);
        grammar_libraries_step.dependOn(&embedded_exe.step);
        const host = b.graph.host.result;
        if (host.os.tag == target.result.os.tag and host.cpu.arch == target.result.cpu.arch) {
            const delivery = b.addSystemCommand(&.{"python3"});
            delivery.addFileArg(b.path("tools/check_grammar_library_delivery.py"));
            delivery.addArtifactArg(capture_dump);
            delivery.addArtifactArg(embedded_dump);
            delivery.addArtifactArg(embedded_exe);
            delivery.addArg(targetName(b, target.result));
            delivery.setCwd(b.path("."));
            expectSuccess(delivery, source_tree);
            grammar_libraries_step.dependOn(&delivery.step);
        }
    }

    const file_enrichment_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/tui/file_enrichment.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{.{ .name = "bbr", .module = bench_core_mod }},
    });
    const file_acquisition_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark/file_acquisition.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "bbr", .module = bench_core_mod },
            .{ .name = "file_enrichment", .module = file_enrichment_bench_mod },
        },
    });
    const file_acquisition_bench = addBenchmark(b, test_step, benchmarks_step, "bbr-file-acquisition-bench", file_acquisition_bench_mod);
    const run_file_acquisition_bench = b.addRunArtifact(file_acquisition_bench);
    if (b.args) |args| run_file_acquisition_bench.addArgs(args);
    const file_acquisition_bench_step = b.step("bench-file-acquisition", "Run the opt-in File Enrichment concurrency benchmark");
    file_acquisition_bench_step.dependOn(&run_file_acquisition_bench.step);

    const buffer_search_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_buffer_search.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "bbr", .module = bench_core_mod },
            .{ .name = "zf", .module = zf.module("zf") },
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
        },
    });
    // Presentation names BuiltInGrammars in its readiness event.
    buffer_search_bench_mod.addAnonymousImport("builtin_grammar_manifest", .{ .root_source_file = b.path("vendors/tree-sitter/manifest.zig.zon") });
    const buffer_search_bench = addBenchmark(b, test_step, benchmarks_step, "bbr-buffer-search-bench", buffer_search_bench_mod);
    const buffer_search_bench_step = b.step("bench-buffer-search", "Run the deterministic large Buffer Search benchmark");
    const run_buffer_search_bench = b.addRunArtifact(buffer_search_bench);
    if (b.args) |args| run_buffer_search_bench.addArgs(args);
    buffer_search_bench_step.dependOn(&run_buffer_search_bench.step);

    const file_cache_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_file_cache.zig"),
        .target = target,
        .optimize = bench_optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "bbr", .module = bench_core_mod },
            .{ .name = "zf", .module = zf.module("zf") },
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
        },
    });
    file_cache_bench_mod.addOptions("build_options", build_options);
    file_cache_bench_mod.addAnonymousImport("builtin_grammar_manifest", .{ .root_source_file = b.path("vendors/tree-sitter/manifest.zig.zon") });
    addTreeSitter(b, file_cache_bench_mod, .linked);
    addRe2(b, file_cache_bench_mod, target, macos_sdk);
    const file_cache_bench = addBenchmark(b, test_step, benchmarks_step, "bbr-file-cache-bench", file_cache_bench_mod);
    const run_file_cache_bench = b.addRunArtifact(file_cache_bench);
    if (b.args) |args| run_file_cache_bench.addArgs(args);
    const file_cache_bench_step = b.step("bench-file-cache", "Run the opt-in M28 File cache benchmark");
    file_cache_bench_step.dependOn(&run_file_cache_bench.step);
    const install_file_cache_bench_step = b.step("install-bench-file-cache", "Install bbr-file-cache-bench for tools/m28-baseline-run.sh");
    install_file_cache_bench_step.dependOn(&b.addInstallArtifact(file_cache_bench, .{}).step);
    const file_cache_bench_exit = b.addRunArtifact(file_cache_bench);
    file_cache_bench_exit.addArg("summarize");
    file_cache_bench_exit.expectExitCode(3);
    _ = file_cache_bench_exit.captureStdErr(.{});
    benchmarks_step.dependOn(&file_cache_bench_exit.step);

    // Live smoke check against real Bitbucket (opt-in; needs BITBUCKET_* env):
    //   zig build check -- <repo-slug> <pr-id>
    const check_cmd = b.addRunArtifact(exe);
    check_cmd.step.dependOn(b.getInstallStep());
    check_cmd.addArg("check");
    if (b.args) |args| check_cmd.addArgs(args);
    const check_step = b.step("check", "Live smoke check against Bitbucket: zig build check -- <repo> <id>");
    check_step.dependOn(&check_cmd.step);

    const blob_check_cmd = b.addRunArtifact(exe);
    blob_check_cmd.step.dependOn(b.getInstallStep());
    blob_check_cmd.addArg("check-blobs");
    if (b.args) |args| blob_check_cmd.addArgs(args);
    const blob_check_step = b.step("check-blobs", "Opt-in Bitbucket file metadata/raw checker");
    blob_check_step.dependOn(&blob_check_cmd.step);

    const acquisition_check_cmd = b.addRunArtifact(exe);
    acquisition_check_cmd.step.dependOn(b.getInstallStep());
    acquisition_check_cmd.addArg("check-acquisition");
    if (b.args) |args| acquisition_check_cmd.addArgs(args);
    const acquisition_check_step = b.step("check-acquisition", "Opt-in Candidate Session acquisition gate");
    acquisition_check_step.dependOn(&acquisition_check_cmd.step);

    // Destructive and PTY checks remain explicit opt-in tiers outside tests.
    const mutation_cmd = b.addRunArtifact(exe);
    mutation_cmd.step.dependOn(b.getInstallStep());
    mutation_cmd.addArg("check-mutation");
    if (b.args) |args| mutation_cmd.addArgs(args);
    const mutation_step = b.step("check-mutation", "Destructive Bitbucket Comment lifecycle check (requires opt-in)");
    mutation_step.dependOn(&mutation_cmd.step);

    const verdict_cmd = b.addRunArtifact(exe);
    verdict_cmd.step.dependOn(b.getInstallStep());
    verdict_cmd.addArg("check-verdict");
    if (b.args) |args| verdict_cmd.addArgs(args);
    const verdict_step = b.step("check-verdict", "Destructive Bitbucket Reviewer Verdict check (requires opt-in)");
    verdict_step.dependOn(&verdict_cmd.step);

    const external_edit_cmd = b.addRunArtifact(exe);
    external_edit_cmd.step.dependOn(b.getInstallStep());
    external_edit_cmd.addArg("external-edit-smoke");
    const external_edit_step = b.step("check-external-edit", "Interactive External Edit PTY check (requires opt-in)");
    external_edit_step.dependOn(&external_edit_cmd.step);

    // `zig build test` runs the core module's tests and the exe module's tests.
    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{ .root_module = test_exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const review_recovery_tests = b.addTest(.{
        .name = "review-recovery-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"Review recovery"},
    });
    const run_review_recovery_tests = b.addRunArtifact(review_recovery_tests);
    const review_recovery_step = b.step("test-review-recovery", "Run Review recovery regression tests");
    review_recovery_step.dependOn(&run_review_recovery_tests.step);
    const version_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/version.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_version_tests = b.addRunArtifact(version_tests);
    const version_command = b.addRunArtifact(test_exe);
    version_command.addArg("--version");
    inline for (.{ "BITBUCKET_USERNAME", "BITBUCKET_TOKEN", "BITBUCKET_WORKSPACE", "HOME", "XDG_CONFIG_HOME" }) |name| {
        version_command.removeEnvironmentVariable(name);
    }
    version_command.expectStdOutEqual(version_line);
    // The core module is C-free. A macOS build links libc implicitly, so a libc call in
    // core compiles there and fails only in the Linux CI jobs. Every host also compiles
    // the core tests for Linux, so that mistake fails in a local `zig build test`.
    const core_linux_tests = b.addTest(.{ .name = "core-linux-tests", .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux }),
        .optimize = optimize,
    }) });
    test_step.dependOn(&core_linux_tests.step);
    const diagnostic_check = addToolCheck(b, "tools/check_diagnostics.py", install_facts, source_tree);
    test_step.dependOn(&diagnostic_check.step);
    for ([_][]const u8{
        "tools/check_xdg_reads.py",         "tools/check_box_glyphs.py",        "tools/check_vendored_grammars.py",
        "tools/check_benchmark_metrics.py", "tools/check_benchmark_builds.py",  "tools/check_doc_symbols.py",
        "tools/check_stdio_writers.py",     "tools/check_error_comparisons.py", "tools/check_search_index.py",
        "tools/check_row_scans.py",         "tools/check_navigation_fields.py", "tools/check_action_errors.py",
        "tools/check_tui_boundaries.py",    "tools/check_task_spawns.py",       "tools/check_read_limits.py",
        "tools/check_dependency_pins.py",   "tools/check_test_reach.py",        "tools/check_review_rules.py",
        "tools/check_test_cache_home.py",   "tools/check_session_ownership.py",
    }) |path| test_step.dependOn(&addToolCheck(b, path, install_facts, source_tree).step);
    const diagnostic_tests = b.addTest(.{ .root_module = test_exe.root_module, .filters = &.{"diagnostics"} });
    const diagnostic_core_tests = b.addTest(.{ .root_module = mod, .filters = &.{"diagnostics"} });
    const diagnostic_step = b.step("test-diagnostics", "Run diagnostic logging checks");
    diagnostic_step.dependOn(&diagnostic_check.step);
    diagnostic_step.dependOn(&b.addRunArtifact(diagnostic_tests).step);
    diagnostic_step.dependOn(&b.addRunArtifact(diagnostic_core_tests).step);
    for ([_][]const u8{ "tests/check_diagnostics_test.py", "tests/diagnostic_types_test.py" }) |path| {
        const run = b.addSystemCommand(&.{"python3"});
        useZigFacts(b, run, install_facts);
        run.addFileArg(b.path(path));
        run.setCwd(b.path("."));
        run.setEnvironmentVariable("ZIG", b.graph.zig_exe);
        expectSuccess(run, source_tree);
        diagnostic_step.dependOn(&run.step);
    }
    const cli_test_step = b.step("test-cli", "Run hermetic Python CLI checks (requires python3)");
    addTestScripts(b, test_exe, install_facts, source_tree, test_step, cli_test_step);

    const re2_tests = b.addTest(.{
        .name = "re2-wrapper-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"RE2 wrapper"},
    });
    const run_re2_tests = b.addRunArtifact(re2_tests);
    const re2_test_step = b.step("test-re2", "Run the native RE2 wrapper smoke tests");
    re2_test_step.dependOn(&run_re2_tests.step);

    const selected_version_hardening_tests = b.addTest(.{
        .name = "selected-version-hardening-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M20 hardening"},
    });
    const run_selected_version_hardening_tests = b.addRunArtifact(selected_version_hardening_tests);
    const selected_version_hardening_test_step = b.step("test-selected-version-hardening", "Run Selected Version hardening tests");
    selected_version_hardening_test_step.dependOn(&run_selected_version_hardening_tests.step);

    const search_kernel_tests = b.addTest(.{
        .name = "search-kernel-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M21 kernel"},
    });
    const run_search_kernel_tests = b.addRunArtifact(search_kernel_tests);
    const search_kernel_test_step = b.step("test-search-kernel", "Run M21 search kernel and reachable-source tests");
    search_kernel_test_step.dependOn(&run_search_kernel_tests.step);

    // The fingerprint and the fake live in the `bbr` module, Presentation and SQLite in the executable.
    const file_read_step = b.step("test-file-read", "Run M22 File read state tests");
    for ([_]*std.Build.Module{ mod, test_exe.root_module }) |root_module| {
        const file_read_tests = b.addTest(.{ .name = "file-read-tests", .root_module = root_module, .filters = &.{"M22 read"} });
        file_read_step.dependOn(&b.addRunArtifact(file_read_tests).step);
    }

    const authored_search_tests = b.addTest(.{
        .name = "authored-search-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M21 authored"},
    });
    const authored_search_step = b.step("test-authored-search", "Run authored Review Search tests");
    authored_search_step.dependOn(&b.addRunArtifact(authored_search_tests).step);

    const reply_ancestry_tests = b.addTest(.{
        .name = "reply-ancestry-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 ancestry"},
    });
    const reply_ancestry_step = b.step("test-reply-ancestry", "Run Reply ancestry presentation tests");
    reply_ancestry_step.dependOn(&b.addRunArtifact(reply_ancestry_tests).step);

    const file_cache_tests = b.addTest(.{
        .name = "file-cache-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M28 cache"},
    });
    const file_cache_test_step = b.step("test-file-cache", "Run M28 File cache benchmark tests");
    file_cache_test_step.dependOn(&b.addRunArtifact(file_cache_tests).step);

    const yank_tests = b.addTest(.{
        .name = "yank-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"yank"},
    });
    const yank_step = b.step("test-yank", "Run Presentation yank tests");
    yank_step.dependOn(&b.addRunArtifact(yank_tests).step);

    const external_edit_tests = b.addTest(.{
        .name = "external-edit-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"External Edit"},
    });
    const external_edit_test_step = b.step("test-external-edit", "Run External Edit lifecycle tests");
    external_edit_test_step.dependOn(&b.addRunArtifact(external_edit_tests).step);

    const inline_tests = b.addTest(.{
        .name = "inline-markdown-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 inline"},
    });
    const inline_step = b.step("test-inline-markdown", "Run inline Markdown presentation tests");
    inline_step.dependOn(&b.addRunArtifact(inline_tests).step);

    const literal_tests = b.addTest(.{
        .name = "literal-code-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 literal"},
    });
    const literal_step = b.step("test-literal-code", "Run literal code presentation tests");
    literal_step.dependOn(&b.addRunArtifact(literal_tests).step);

    const code_tests = b.addTest(.{ .name = "code-highlighting-tests", .root_module = test_exe.root_module, .filters = &.{"M23 highlighting"} });
    const code_step = b.step("test-code-highlighting", "Run fenced-code Highlighting tests");
    code_step.dependOn(&b.addRunArtifact(code_tests).step);

    const scrollbar_tests = b.addTest(.{
        .name = "scrollbar-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M30 scrollbar"},
    });
    const scrollbar_step = b.step("test-scrollbars", "Run M30 scroll bar tests");
    scrollbar_step.dependOn(&b.addRunArtifact(scrollbar_tests).step);

    const disclosure_toggle_tests = b.addTest(.{ .name = "disclosure-toggle-tests", .root_module = test_exe.root_module, .filters = &.{"pending disclosure toggle"} });
    const disclosure_toggle_step = b.step("test-disclosure-toggle", "Run the tests of a disclosure toggle before the previous build lands");
    disclosure_toggle_step.dependOn(&b.addRunArtifact(disclosure_toggle_tests).step);

    const rehighlight_tests = b.addTest(.{ .name = "rehighlight-tests", .root_module = test_exe.root_module, .filters = &.{"M33 rehighlight"} });
    const rehighlight_step = b.step("test-rehighlight", "Run M33 re-highlight tests");
    rehighlight_step.dependOn(&b.addRunArtifact(rehighlight_tests).step);

    const builtin_grammar_step = b.step("test-builtin-grammars", "Run M27 BuiltInGrammar and Injection tests");
    for ([_]*std.Build.Module{ mod, test_exe.root_module }) |root_module| {
        const builtin_grammar_tests = b.addTest(.{ .name = "builtin-grammar-tests", .root_module = root_module, .filters = &.{"M27"} });
        builtin_grammar_step.dependOn(&b.addRunArtifact(builtin_grammar_tests).step);
    }

    const terminal_text_step = b.step("test-terminal-text", "Run terminal text filter and rejection redaction tests");
    for ([_]*std.Build.Module{ mod, test_exe.root_module }) |root_module| {
        const terminal_text_tests = b.addTest(.{ .name = "terminal-text-tests", .root_module = root_module, .filters = &.{"terminal text:"} });
        terminal_text_step.dependOn(&b.addRunArtifact(terminal_text_tests).step);
    }

    const credential_transport_tests = b.addTest(.{ .name = "credential-transport-tests", .root_module = mod, .filters = &.{"credential transport:"} });
    const credential_transport_step = b.step("test-credential-transport", "Run the loopback Credential redirect and proxy tests");
    credential_transport_step.dependOn(&b.addRunArtifact(credential_transport_tests).step);

    const container_tests = b.addTest(.{
        .name = "container-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 containers"},
    });
    const container_step = b.step("test-containers", "Run list and quote presentation tests");
    container_step.dependOn(&b.addRunArtifact(container_tests).step);

    const link_tests = b.addTest(.{
        .name = "link-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 links"},
    });
    const link_step = b.step("test-links", "Run link and reference presentation tests");
    link_step.dependOn(&b.addRunArtifact(link_tests).step);

    const table_tests = b.addTest(.{
        .name = "table-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 tables"},
    });
    const table_step = b.step("test-tables", "Run table presentation tests");
    table_step.dependOn(&b.addRunArtifact(table_tests).step);

    const emoji_tests = b.addTest(.{
        .name = "emoji-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 emoji"},
    });
    const emoji_step = b.step("test-emoji", "Run emoji conversion and search tests");
    emoji_step.dependOn(&b.addRunArtifact(emoji_tests).step);

    const acceptance_tests = b.addTest(.{
        .name = "m23-acceptance-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M23 acceptance"},
    });
    const acceptance_step = b.step("test-m23-acceptance", "Run combined M23 acceptance tests");
    acceptance_step.dependOn(&b.addRunArtifact(acceptance_tests).step);

    // M24 tests live in both the `bbr` module and the executable module.
    const browser_step = b.step("test-browser", "Run M24 Browser tests");
    for ([_]*std.Build.Module{ mod, test_exe.root_module }) |module| {
        const browser_tests = b.addTest(.{ .name = "browser-tests", .root_module = module, .filters = &.{"M24"} });
        browser_step.dependOn(&b.addRunArtifact(browser_tests).step);
    }
    const comment_overview_tests = b.addTest(.{
        .name = "comment-overview-tests",
        .root_module = test_exe.root_module,
        .filters = &.{"M29 overview"},
    });
    const comment_overview_step = b.step("test-comment-overview", "Run Comment Overview tests");
    comment_overview_step.dependOn(&b.addRunArtifact(comment_overview_tests).step);

    const fixture_mod = b.createModule(.{
        .root_source_file = b.path("tests/user_grammar_fixture.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fixture_mod.addIncludePath(b.path("vendors/tree-sitter/runtime/include"));
    fixture_mod.addCSourceFile(.{ .file = b.path("vendors/tree-sitter/javascript/src/parser.c"), .flags = &.{"-std=c11"} });
    fixture_mod.addCSourceFile(.{ .file = b.path("vendors/tree-sitter/javascript/src/scanner.c"), .flags = &.{"-std=c11"} });
    const grammar_fixture = b.addLibrary(.{ .name = "bbr-user-grammar-fixture", .linkage = .dynamic, .root_module = fixture_mod });

    // Only this test artifact gets the fixture path, so the bbr executable never depends on the fixture library.
    const loader_fixture = b.addOptions();
    loader_fixture.addOptionPath("library", grammar_fixture.getEmittedBin());
    const loader_mod = b.createModule(.{
        .root_source_file = b.path("src/highlight/grammar_libraries_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "bbr", .module = mod }},
    });
    loader_mod.addOptions("grammar_library_fixture", loader_fixture);
    addTreeSitter(b, loader_mod, .linked);
    addRe2(b, loader_mod, target, macos_sdk);
    const loader_tests = b.addTest(.{ .name = "grammar-library-loader-tests", .root_module = loader_mod, .filters = &.{"M33"} });
    const run_loader_tests = b.addRunArtifact(loader_tests);
    b.step("test-grammar-library-loader", "Run the GrammarLibrary loader tests with the fixture GrammarLibrary").dependOn(&run_loader_tests.step);
    test_step.dependOn(&run_loader_tests.step);

    const lifecycle_mod = b.createModule(.{
        .root_source_file = b.path("tests/grammar_cli_integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const highlight_runtime = b.createModule(.{
        .root_source_file = b.path("src/highlight/runtime.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "bbr", .module = mod }},
    });
    addTreeSitter(b, highlight_runtime, .linked);
    addRe2(b, highlight_runtime, target, macos_sdk);
    lifecycle_mod.addImport("highlight_runtime", highlight_runtime);
    const lifecycle_test = b.addExecutable(.{ .name = "grammar-cli-integration", .root_module = lifecycle_mod });
    const run_user_grammar_load_test = b.addRunArtifact(lifecycle_test);
    run_user_grammar_load_test.addArtifactArg(test_exe);
    run_user_grammar_load_test.addArtifactArg(grammar_fixture);
    run_user_grammar_load_test.addArtifactArg(lifecycle_test);
    run_user_grammar_load_test.addArg("load-smoke");
    expectSuccess(run_user_grammar_load_test, source_tree);
    const user_grammar_load_test_step = b.step("test-user-grammar-load", "Run the native UserGrammar fixture load smoke test");
    user_grammar_load_test_step.dependOn(&run_user_grammar_load_test.step);
    const run_lifecycle_test = b.addRunArtifact(lifecycle_test);
    run_lifecycle_test.addArtifactArg(test_exe);
    run_lifecycle_test.addArtifactArg(grammar_fixture);
    run_lifecycle_test.addArtifactArg(lifecycle_test);
    expectSuccess(run_lifecycle_test, source_tree);
    const user_grammar_test_step = b.step("test-user-grammar", "Run the native UserGrammar load and CLI lifecycle fixture");
    user_grammar_test_step.dependOn(&run_lifecycle_test.step);

    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_version_tests.step);
    test_step.dependOn(&version_command.step);
    test_step.dependOn(&b.addFmt(.{ .paths = &.{ "build.zig", "src", "tests" }, .check = true }).step);
    test_step.dependOn(&run_lifecycle_test.step);
    test_step.dependOn(cli_test_step);

    const pack_tests = b.addTest(.{ .name = "pack-grammar-libraries-tests", .root_module = pack_tools.pack.root_module });
    const run_pack_tests = b.addRunArtifact(pack_tests);
    test_step.dependOn(&run_pack_tests.step);
    b.step("test-grammar-library-pack", "Run the tests of tools/pack_grammar_libraries.zig").dependOn(&run_pack_tests.step);
    if (exe != test_exe) requireLinkedTests(b, exe.root_module);
}

/// An embedded `exe` imports the packed GrammarLibraries, so a test on its module runs the whole pack pipeline.
fn requireLinkedTests(b: *std.Build, embedded_root: *std.Build.Module) void {
    var seen: std.AutoArrayHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var pending: std.ArrayList(*std.Build.Step) = .empty;
    for (b.top_level_steps.values()) |top| pending.append(b.allocator, &top.step) catch @panic("OOM");
    while (pending.pop()) |step| {
        if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
        pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
        const compile = step.cast(std.Build.Step.Compile) orelse continue;
        if (compile.kind == .@"test" and compile.root_module == embedded_root) std.process.fatal(
            "build.zig: the test '{s}' uses exe.root_module, which packs every GrammarLibrary. Use .root_module = test_exe.root_module.",
            .{compile.name},
        );
    }
}

/// The parts that every bbr executable shares. Only the GrammarDelivery differs between the installed
/// executable, the linked executable of the tests, and the embedded executable of `test-grammar-libraries`.
const Bbr = struct {
    core: *std.Build.Module,
    vaxis: *std.Build.Module,
    zf: *std.Build.Module,
    build_options: *std.Build.Step.Options,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    macos_sdk: ?[]const u8,
    /// Null for a target that `supportsGrammarLibraries` refuses.
    grammar_libraries: ?*std.Build.Module,

    fn executable(bbr: Bbr, b: *std.Build, delivery: GrammarDelivery) *std.Build.Step.Compile {
        const root = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = bbr.target,
            .optimize = bbr.optimize,
            // The vendored SQLite amalgamation is compiled into the executable (it
            // needs libc). The pure `bbr` module stays C-free so its tests run with
            // no C toolchain — the persistence seam is faked there (ADR-0003, 0006).
            .link_libc = true,
            // A release binary carries no DWARF debug info.
            .strip = bbr.optimize != .Debug,
            .imports = &.{
                .{ .name = "bbr", .module = bbr.core },
                .{ .name = "vaxis", .module = bbr.vaxis },
                .{ .name = "zf", .module = bbr.zf },
            },
        });
        root.addOptions("build_options", bbr.build_options);
        root.addAnonymousImport("bbr_verbs_md", .{ .root_source_file = b.path("skills/bbr/VERBS.md") });
        root.addAnonymousImport("bbr_skill_md", .{ .root_source_file = b.path("skills/bbr/SKILL.md") });
        addSqlite(b, root);
        addTreeSitter(b, root, delivery);
        addRe2(b, root, bbr.target, bbr.macos_sdk);
        if (delivery == .embedded) root.addImport("grammar_libraries", bbr.grammar_libraries.?);
        return b.addExecutable(.{ .name = "bbr", .root_module = root });
    }
};

fn supportsGrammarLibraries(target: std.Target) bool {
    return target.os.tag == .macos or (target.os.tag == .linux and target.isGnuLibC());
}

/// `<os>-<arch>`, such as `macos-aarch64`. It names the folder of the GrammarLibraries of a target.
fn targetName(b: *std.Build, target: std.Target) []const u8 {
    return b.fmt("{s}-{s}", .{ @tagName(target.os.tag), @tagName(target.cpu.arch) });
}

const PackTools = struct {
    xz_pack: *std.Build.Step.Compile,
    pack: *std.Build.Step.Compile,
};

const GrammarLibraries = struct {
    /// The `grammar_libraries` module of the M33 SPEC section "Embedded GrammarLibrary table".
    module: *std.Build.Module,
    /// The run of the pack tool. It fails when a stream does not decode to its GrammarLibrary.
    pack: *std.Build.Step.Run,
    /// Each GrammarLibrary under its `file_name`, when the caller asked for them.
    installable: ?std.Build.LazyPath,
};

/// Builds one GrammarLibrary per BuiltInGrammar for `target`, compresses each with the pinned encoder,
/// and packs the streams and their pins into the `grammar_libraries` module.
fn addGrammarLibraries(b: *std.Build, tools: PackTools, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, installable: bool) GrammarLibraries {
    const pack = b.addRunArtifact(tools.pack);
    const output = pack.addOutputDirectoryArg("grammar-libraries");
    pack.addArgs(&.{ targetName(b, target.result), if (target.result.os.tag == .macos) "dylib" else "so" });
    const libraries = if (installable) libraries: {
        pack.addArg("--libraries");
        break :libraries pack.addOutputDirectoryArg("libraries");
    } else null;
    const prefix_map = b.fmt("-ffile-prefix-map={s}=.", .{b.build_root.path orelse "."});
    inline for (@typeInfo(@TypeOf(tree_sitter_manifest.grammars)).@"struct".fields) |field| {
        const grammar = @field(tree_sitter_manifest.grammars, field.name);
        const library_mod = b.createModule(.{ .target = target, .optimize = optimize, .strip = true, .link_libc = true });
        inline for (grammar.sources) |source| {
            library_mod.addIncludePath(b.path(b.pathJoin(&.{ "vendors/tree-sitter", std.fs.path.dirname(source).? })));
            library_mod.addCSourceFile(.{ .file = b.path("vendors/tree-sitter/" ++ source), .flags = &.{ "-std=c11", prefix_map } });
        }
        const library = b.addLibrary(.{ .name = "bbr-grammar-" ++ field.name, .linkage = .dynamic, .root_module = library_mod });
        const compress = b.addRunArtifact(tools.xz_pack);
        compress.addFileArg(library.getEmittedBin());
        const stream = compress.addOutputFileArg(field.name ++ ".xz");
        pack.addArg(field.name);
        pack.addFileArg(library.getEmittedBin());
        pack.addFileArg(stream);
    }
    return .{
        .module = b.createModule(.{ .root_source_file = output.path(b, "grammar_libraries.zig") }),
        .pack = pack,
        .installable = libraries,
    };
}

/// The host tool `tools/pack_grammar_libraries.zig`. It needs only std.
fn addPackTool(b: *std.Build) *std.Build.Step.Compile {
    const stored_stream = b.createModule(.{ .root_source_file = b.path("src/highlight/xz_stored_stream.zig"), .target = b.graph.host });
    return b.addExecutable(.{ .name = "pack_grammar_libraries", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/pack_grammar_libraries.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "xz_stored_stream", .module = stored_stream }},
    }) });
}

/// The xz encoder of liblzma from the pinned XZ Utils package, linked into the host tool `tools/xz_pack.zig`.
/// The M33 SPEC section "Compression with xz" gives the files, the macros, and the reasons.
fn addXzPack(b: *std.Build) *std.Build.Step.Compile {
    const xz = b.dependency("xz", .{});
    const host = b.graph.host;
    const liblzma_mod = b.createModule(.{ .target = host, .optimize = .ReleaseFast, .link_libc = true });
    for ([_][]const u8{ "api", "common", "check", "lz", "lzma", "rangecoder", "simple", "delta" }) |folder| {
        liblzma_mod.addIncludePath(xz.path(b.fmt("src/liblzma/{s}", .{folder})));
    }
    liblzma_mod.addIncludePath(xz.path("src/common"));
    for ([_][]const u8{
        "HAVE_STDBOOL_H",  "HAVE__BOOL",         "HAVE_STDINT_H",      "HAVE_INTTYPES_H", "HAVE_CHECK_CRC32",
        "HAVE_ENCODERS",   "HAVE_ENCODER_LZMA1", "HAVE_ENCODER_LZMA2", "HAVE_MF_BT4",     "NDEBUG",
        "LZMA_API_STATIC",
    }) |macro| liblzma_mod.addCMacro(macro, "1");
    switch (host.result.cpu.arch) {
        .x86_64, .aarch64 => liblzma_mod.addCMacro("TUKLIB_FAST_UNALIGNED_ACCESS", "1"),
        else => {},
    }
    if (host.result.os.tag == .linux) liblzma_mod.addCMacro("_POSIX_C_SOURCE", "200809L");
    liblzma_mod.addCSourceFiles(.{
        .root = xz.path("src/liblzma"),
        .files = &.{
            "common/common.c",                    "common/block_util.c",           "common/filter_common.c",
            "common/index.c",                     "common/stream_flags_common.c",  "common/vli_size.c",
            "common/block_encoder.c",             "common/block_header_encoder.c", "common/filter_encoder.c",
            "common/filter_flags_encoder.c",      "common/index_encoder.c",        "common/stream_encoder.c",
            "common/stream_flags_encoder.c",      "common/vli_encoder.c",          "check/check.c",
            "check/crc32_fast.c",                 "lz/lz_encoder.c",               "lz/lz_encoder_mf.c",
            "lzma/lzma_encoder_presets.c",        "lzma/lzma_encoder.c",           "lzma/lzma_encoder_optimum_fast.c",
            "lzma/lzma_encoder_optimum_normal.c", "lzma/lzma2_encoder.c",          "lzma/fastpos_table.c",
            "rangecoder/price_table.c",
        },
        .flags = &.{"-std=c99"},
    });
    const liblzma = b.addLibrary(.{ .name = "lzma", .linkage = .static, .root_module = liblzma_mod });
    const tool_mod = b.createModule(.{
        .root_source_file = b.path("tools/xz_pack.zig"),
        .target = host,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    tool_mod.addIncludePath(xz.path("src/liblzma/api"));
    tool_mod.linkLibrary(liblzma);
    return b.addExecutable(.{ .name = "xz_pack", .root_module = tool_mod });
}

/// The test step gets its own Compile step. Nothing asks for its binary, so it checks the
/// benchmark with -fno-emit-bin and skips code generation and the link. `build-benchmarks`
/// builds the binary, so CI also catches code generation and link errors.
fn addBenchmark(b: *std.Build, test_step: *std.Build.Step, build_step: *std.Build.Step, name: []const u8, root_module: *std.Build.Module) *std.Build.Step.Compile {
    test_step.dependOn(&b.addExecutable(.{ .name = name, .root_module = root_module }).step);
    const exe = b.addExecutable(.{ .name = name, .root_module = root_module });
    _ = exe.getEmittedBin();
    build_step.dependOn(&exe.step);
    return exe;
}

/// Captures the output of `run` and caches it until the source tree digest changes.
/// A Run step that inherits the terminal holds a global lock while it runs, so such steps
/// never run in parallel. A check that reads state the digest does not cover, such as the
/// HEAD commit of the checkout, must not use this.
fn expectSuccess(run: *std.Build.Step.Run, source_tree: std.Build.LazyPath) void {
    run.expectExitCode(0);
    run.addFileInput(source_tree);
}

/// Hashes every source file and the tool versions on each build. Checks depend on the digest
/// file, so a no-op build gets them from the cache.
fn sourceTreeDigest(b: *std.Build) std.Build.LazyPath {
    const digest = b.addSystemCommand(&.{"python3"});
    digest.addFileArg(b.path("tools/source_tree_digest.py"));
    digest.addDirectoryArg(b.path("."));
    digest.has_side_effects = true;
    const output = digest.addOutputFileArg("source-tree.digest");
    digest.addArg(@import("builtin").zig_version_string);
    return output;
}

/// Runs a tools/ check over the whole source tree.
fn addToolCheck(b: *std.Build, path: []const u8, facts: *std.Build.Step.InstallArtifact, source_tree: std.Build.LazyPath) *std.Build.Step.Run {
    const check = b.addSystemCommand(&.{"python3"});
    useZigFacts(b, check, facts);
    check.addFileArg(b.path(path));
    check.addDirectoryArg(b.path("."));
    expectSuccess(check, source_tree);
    return check;
}

/// A Zig package that bbr links: its name in the build.zig.zon of `parent` (bbr when null) and its licence file.
/// `vendored` holds licence files that the package names but does not ship.
const ZigPackage = struct {
    name: []const u8,
    parent: ?[]const u8 = null,
    licence: []const u8,
    vendored: ?VendoredLicences = null,
};

/// Licence files copied from the package repository at `commit` into vendors/<package name>/.
/// `package_hash` is the package hash of that commit. The build fails when the resolved package has another hash.
const VendoredLicences = struct {
    repository: []const u8,
    commit: []const u8,
    package_hash: []const u8,
    files: []const struct { path: []const u8, sha256: []const u8 },
};

/// THIRD_PARTY_NOTICES holds the licence of each package. A parent comes before its packages.
const zig_packages = [_]ZigPackage{
    .{ .name = "vaxis", .licence = "LICENSE" },
    .{ .name = "zf", .licence = "LICENSE" },
    .{ .name = "xz", .licence = "COPYING.0BSD" },
    .{ .name = "zigimg", .parent = "vaxis", .licence = "LICENSE" },
    .{ .name = "uucode", .parent = "vaxis", .licence = "LICENSE.md", .vendored = @import("vendors/uucode/manifest.zig.zon") },
};

const licence_file_count = count: {
    var total = 0;
    for (zig_packages) |package| total += 1 + if (package.vendored) |vendored| vendored.files.len else 0;
    break :count total;
};

/// `zig build notices` writes zig-out/THIRD_PARTY_NOTICES for a release archive.
/// The test step checks that the file holds each licence file of zig_packages once,
/// and that each vendored licence file matches its checksum.
fn addNotices(b: *std.Build, test_step: *std.Build.Step, source_tree: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const notices_step = b.step("notices", "Write THIRD_PARTY_NOTICES for a release archive");
    const generate = b.addSystemCommand(&.{"python3"});
    generate.addFileArg(b.path("tools/third_party_notices.py"));
    generate.setCwd(b.path("."));
    generate.addArg(".");
    // The script also reads the vendored manifests and licences. The source tree digest covers them,
    // and each Zig package licence is a file argument.
    expectSuccess(generate, source_tree);
    const notices = generate.addOutputFileArg("THIRD_PARTY_NOTICES");
    const check = b.addTest(.{
        .name = "third-party-notices-tests",
        .root_module = b.createModule(.{ .root_source_file = b.path("tests/third_party_notices.zig"), .target = b.graph.host }),
    });
    var names: [zig_packages.len][]const u8 = undefined;
    var hashes: [zig_packages.len][]const u8 = undefined;
    var shown: [licence_file_count][]const u8 = undefined;
    var sha256: [licence_file_count][]const u8 = undefined;
    var file_packages: [licence_file_count]usize = undefined;
    var file_count: usize = 0;
    var dependencies: [zig_packages.len]*std.Build.Dependency = undefined;
    requireListed(b, b, &.{ notices_step, test_step });
    for (zig_packages, 0..) |package, index| {
        const owner = if (package.parent) |parent| dependencies[packageIndex(parent).?].builder else b;
        const dependency = owner.lazyDependency(package.name, .{ .target = target, .optimize = optimize }) orelse return;
        requireListed(b, dependency.builder, &.{ notices_step, test_step });
        dependencies[index] = dependency;
        names[index] = package.name;
        hashes[index] = dependency.builder.pkg_hash;
        const licence = .{ package.licence, dependency.path(package.licence), "" };
        const vendored_files = if (package.vendored) |vendored| vendored.files else &.{};
        for (0..1 + vendored_files.len) |part| {
            const label, const file, const checksum = if (part == 0) licence else vendored: {
                const vendored = package.vendored.?;
                const entry = vendored_files[part - 1];
                break :vendored .{
                    b.fmt("{s} (vendored from {s} at commit {s})", .{ entry.path, vendored.repository, vendored.commit }),
                    b.path(b.fmt("vendors/{s}/{s}", .{ package.name, entry.path })),
                    entry.sha256,
                };
            };
            generate.addArgs(&.{ "--zig-package", package.name, hashes[index], label });
            generate.addFileArg(file);
            check.root_module.addAnonymousImport(b.fmt("licence_{d}", .{file_count}), .{ .root_source_file = file });
            shown[file_count] = label;
            sha256[file_count] = checksum;
            file_packages[file_count] = index;
            file_count += 1;
        }
        if (package.vendored) |vendored| if (!std.mem.eql(u8, vendored.package_hash, hashes[index])) {
            const fail = b.addFail(b.fmt(
                "vendors/{s}/manifest.zig.zon: .package_hash {s} is not the resolved {s} package {s}. Vendor the licence files of the new commit and update the manifest.",
                .{ package.name, vendored.package_hash, package.name, hashes[index] },
            ));
            notices_step.dependOn(&fail.step);
            test_step.dependOn(&fail.step);
        };
    }
    const options = b.addOptions();
    options.addOption([]const []const u8, "names", &names);
    options.addOption([]const []const u8, "hashes", &hashes);
    options.addOption([]const []const u8, "files", &shown);
    options.addOption([]const []const u8, "sha256", &sha256);
    options.addOption([]const usize, "packages", &file_packages);
    check.root_module.addOptions("zig_packages", options);
    check.root_module.addAnonymousImport("third_party_notices", .{ .root_source_file = notices });
    test_step.dependOn(&b.addRunArtifact(check).step);
    notices_step.dependOn(&b.addInstallFile(notices, "THIRD_PARTY_NOTICES").step);
}

/// Fails `steps` when `owner` has a dependency that zig_packages does not list.
fn requireListed(b: *std.Build, owner: *std.Build, steps: []const *std.Build.Step) void {
    for (owner.available_deps) |dependency| {
        if (packageIndex(dependency[0]) != null) continue;
        const fail = b.addFail(b.fmt(
            "Zig package {s} is no entry of zig_packages in build.zig. Add it with its licence file for THIRD_PARTY_NOTICES.",
            .{dependency[0]},
        ));
        for (steps) |step| step.dependOn(&fail.step);
    }
}

fn packageIndex(name: []const u8) ?usize {
    for (zig_packages, 0..) |package, index| {
        if (std.mem.eql(u8, package.name, name)) return index;
    }
    return null;
}

const TestScript = enum { python, shell, cli, ci };

/// The first suffix that ends a tests/ file name decides where the file runs.
const test_script_suffixes = [_]struct { []const u8, TestScript }{
    .{ "_cli_test.py", .cli },
    .{ "_ci_test.py", .ci },
    .{ "_test.py", .python },
    .{ "_test.sh", .shell },
};

/// Files in tests/ that tests use and that run in no step of their own.
const test_support_files = [_][]const u8{
    "cli_env.py",
    "zig_fixture.py",
    "validate_release.sh",
    "grammar_cli_integration.zig",
    "user_grammar_fixture.zig",
    "third_party_notices.zig",
};

/// Builds the host parser before Python reads its executable path.
fn useZigFacts(b: *std.Build, run: *std.Build.Step.Run, install: *std.Build.Step.InstallArtifact) void {
    run.setEnvironmentVariable("BBR_ZIG_FACTS", b.getInstallPath(.bin, "zig_facts"));
    run.step.dependOn(&install.step);
    run.addFileInput(install.artifact.getEmittedBin());
}

/// Runs each tests/ script by the suffix of its name, so a new test needs no registration.
/// The `test` step fails on a file that fits no suffix and is not a support file.
fn addTestScripts(b: *std.Build, exe: *std.Build.Step.Compile, facts: *std.Build.Step.InstallArtifact, source_tree: std.Build.LazyPath, test_step: *std.Build.Step, cli_test_step: *std.Build.Step) void {
    const io = b.graph.io;
    var dir = b.build_root.handle.openDir(io, "tests", .{ .iterate = true }) catch |err|
        std.process.fatal("cannot open tests/: {s}", .{@errorName(err)});
    defer dir.close(io);
    var entries = dir.iterate();
    files: while (entries.next(io) catch |err| std.process.fatal("cannot list tests/: {s}", .{@errorName(err)})) |entry| {
        if (entry.kind != .file or entry.name[0] == '.') continue;
        for (test_support_files) |name| {
            if (std.mem.eql(u8, entry.name, name)) continue :files;
        }
        const path = b.fmt("tests/{s}", .{entry.name});
        const script = for (test_script_suffixes) |suffix| {
            if (std.mem.endsWith(u8, entry.name, suffix[0])) break suffix[1];
        } else {
            test_step.dependOn(&b.addFail(b.fmt(
                "{s} runs in no step. Name a test *_test.py or *_test.sh for `zig build test`, *_cli_test.py for `zig build test-cli`, or *_ci_test.py for CI, or add a support file to test_support_files in build.zig.",
                .{path},
            )).step);
            continue;
        };
        const run = switch (script) {
            .ci => continue,
            .python, .cli => b.addSystemCommand(&.{"python3"}),
            .shell => b.addSystemCommand(&.{"sh"}),
        };
        run.addFileArg(b.path(path));
        run.setCwd(b.path("."));
        expectSuccess(run, source_tree);
        if (script != .cli) {
            useZigFacts(b, run, facts);
            // A test that compiles Zig uses the compiler of this build, also when PATH has none.
            run.setEnvironmentVariable("ZIG", b.graph.zig_exe);
            test_step.dependOn(&run.step);
            continue;
        }
        run.addArtifactArg(exe);
        // A developer's saved Profile or Credential variables would let a check pass only on that machine.
        run.clearEnvironment();
        if (b.graph.environ_map.get("PATH")) |env_path| run.setEnvironmentVariable("PATH", env_path);
        run.setEnvironmentVariable("BBR_TEST_CLI", "1");
        cli_test_step.dependOn(&run.step);
    }
}

fn resolveVersion(b: *std.Build) []const u8 {
    const environment = &b.graph.environ_map;
    const explicit: version_identity.Explicit = .{
        .epoch = environment.get("SOURCE_DATE_EPOCH"),
        .commit = environment.get("BBR_VERSION_COMMIT"),
        .sequence = environment.get("BBR_VERSION_SEQUENCE"),
        .dirty = environment.get("BBR_VERSION_DIRTY"),
    };
    const git: version_identity.Git = if (explicit.active()) .{} else .{
        .epoch = runGit(b, &.{ "log", "-1", "--format=%ct", "HEAD" }),
        .commit = runGit(b, &.{ "rev-parse", "HEAD" }),
        .tags = runGit(b, &.{ "for-each-ref", "--points-at=HEAD", "--format=%(refname:short)%09%(objecttype)", "refs/tags" }),
        .status = runGit(b, &.{
            "status",
            "--porcelain=v1",
            "--untracked-files=all",
            "--ignored=no",
            "--",
            "build.zig",
            "build.zig.zon",
            "build",
            "src",
            "tests",
            "tools/pack_grammar_libraries.zig",
            "tools/xz_pack.zig",
            "vendors",
            ".github/workflows",
        }),
    };
    return version_identity.resolve(b.allocator, explicit, git) catch |err| switch (err) {
        error.IncompleteExplicitMetadata => std.process.fatal(
            "explicit version metadata requires SOURCE_DATE_EPOCH, BBR_VERSION_COMMIT, BBR_VERSION_SEQUENCE, and BBR_VERSION_DIRTY together",
            .{},
        ),
        error.MissingGitMetadata => std.process.fatal(
            "Git metadata is unavailable; set SOURCE_DATE_EPOCH, BBR_VERSION_COMMIT, BBR_VERSION_SEQUENCE, and BBR_VERSION_DIRTY together",
            .{},
        ),
        else => std.process.fatal("cannot determine bbr version: {s}", .{@errorName(err)}),
    };
}

fn runGit(b: *std.Build, arguments: []const []const u8) ?[]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(b.allocator, &.{ "git", "-C", b.build_root.path orelse "." }) catch @panic("OOM");
    argv.appendSlice(b.allocator, arguments) catch @panic("OOM");
    var exit_code: u8 = 0;
    return b.runAllowFail(argv.items, &exit_code, .ignore) catch null;
}

/// Compiles the vendored runtime into `mod`, and embeds each Grammar query as `<tag>_highlights`,
/// `<tag>_injections`, or `<tag>_locals`. A `linked` module also gets the parser of every BuiltInGrammar.
/// `mod` reads the delivery from the import `grammar_delivery`.
fn addTreeSitter(b: *std.Build, mod: *std.Build.Module, delivery: GrammarDelivery) void {
    const options = b.addOptions();
    options.addOption(GrammarDelivery, "delivery", delivery);
    mod.addOptions("grammar_delivery", options);
    mod.addAnonymousImport("builtin_grammar_manifest", .{ .root_source_file = b.path("vendors/tree-sitter/manifest.zig.zon") });
    mod.addIncludePath(b.path("vendors/tree-sitter/runtime/include"));
    mod.addIncludePath(b.path("vendors/tree-sitter/runtime/src"));
    mod.addCSourceFile(.{ .file = b.path("vendors/tree-sitter/runtime/src/lib.c"), .flags = &.{ "-std=c11", "-D_DEFAULT_SOURCE", "-fno-sanitize=undefined" } });

    inline for (@typeInfo(@TypeOf(tree_sitter_manifest.grammars)).@"struct".fields) |field| {
        const grammar = @field(tree_sitter_manifest.grammars, field.name);
        if (delivery == .linked) inline for (grammar.sources) |source| {
            mod.addIncludePath(b.path(b.pathJoin(&.{ "vendors/tree-sitter", std.fs.path.dirname(source).? })));
            mod.addCSourceFile(.{ .file = b.path("vendors/tree-sitter/" ++ source), .flags = &.{"-std=c11"} });
        };
        inline for (.{ "highlights", "injections", "locals" }) |kind| {
            const query: ?[]const u8 = @field(grammar, kind);
            if (query) |path| mod.addAnonymousImport(field.name ++ "_" ++ kind, .{ .root_source_file = b.path("vendors/tree-sitter/" ++ path) });
        }
    }
}

fn addRe2(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, macos_sdk: ?[]const u8) void {
    const cpp_flags: []const []const u8 = if (macos_sdk != null)
        &.{ "-std=c++17", "-fno-sanitize=undefined", "-Wno-elaborated-enum-base" }
    else
        &.{ "-std=c++17", "-fno-sanitize=undefined" };
    const sources = [_][]const u8{
        "bbr_re2.cc",
        "re2/bitmap256.cc",
        "re2/bitstate.cc",
        "re2/compile.cc",
        "re2/dfa.cc",
        "re2/filtered_re2.cc",
        "re2/mimics_pcre.cc",
        "re2/nfa.cc",
        "re2/onepass.cc",
        "re2/parse.cc",
        "re2/perl_groups.cc",
        "re2/prefilter.cc",
        "re2/prefilter_tree.cc",
        "re2/prog.cc",
        "re2/re2.cc",
        "re2/regexp.cc",
        "re2/set.cc",
        "re2/simplify.cc",
        "re2/tostring.cc",
        "re2/unicode_casefold.cc",
        "re2/unicode_groups.cc",
        "util/rune.cc",
        "util/strutil.cc",
    };
    mod.addIncludePath(b.path("vendors/re2"));
    mod.addIncludePath(b.path("vendors/abseil"));
    mod.addCSourceFiles(.{
        .root = b.path("vendors/re2"),
        .files = &sources,
        .flags = cpp_flags,
        .language = .cpp,
    });
    const abseil_sources = [_][]const u8{
        "absl/base/internal/cycleclock.cc",
        "absl/base/internal/low_level_alloc.cc",
        "absl/base/internal/raw_logging.cc",
        "absl/base/internal/spinlock.cc",
        "absl/base/internal/spinlock_wait.cc",
        "absl/base/internal/strerror.cc",
        "absl/base/internal/sysinfo.cc",
        "absl/base/internal/thread_identity.cc",
        "absl/base/internal/throw_delegate.cc",
        "absl/base/internal/unscaledcycleclock.cc",
        "absl/base/log_severity.cc",
        "absl/container/internal/raw_hash_set.cc",
        "absl/container/internal/hashtablez_sampler.cc",
        "absl/container/internal/hashtablez_sampler_force_weak_definition.cc",
        "absl/debugging/internal/demangle.cc",
        "absl/debugging/internal/demangle_rust.cc",
        "absl/debugging/internal/decode_rust_punycode.cc",
        "absl/debugging/internal/elf_mem_image.cc",
        "absl/debugging/internal/utf8_for_code_point.cc",
        "absl/debugging/internal/address_is_readable.cc",
        "absl/debugging/internal/examine_stack.cc",
        "absl/debugging/internal/vdso_support.cc",
        "absl/debugging/stacktrace.cc",
        "absl/debugging/symbolize.cc",
        "absl/debugging/leak_check.cc",
        "absl/hash/internal/city.cc",
        "absl/hash/internal/hash.cc",
        "absl/hash/internal/low_level_hash.cc",
        "absl/log/globals.cc",
        "absl/log/log_sink.cc",
        "absl/log/internal/check_op.cc",
        "absl/log/internal/globals.cc",
        "absl/log/internal/log_format.cc",
        "absl/log/internal/log_message.cc",
        "absl/log/internal/log_sink_set.cc",
        "absl/log/internal/nullguard.cc",
        "absl/log/internal/proto.cc",
        "absl/log/internal/structured_proto.cc",
        "absl/numeric/int128.cc",
        "absl/strings/ascii.cc",
        "absl/strings/charconv.cc",
        "absl/strings/match.cc",
        "absl/strings/numbers.cc",
        "absl/strings/str_cat.cc",
        "absl/strings/internal/charconv_bigint.cc",
        "absl/strings/internal/charconv_parse.cc",
        "absl/strings/internal/memutil.cc",
        "absl/strings/internal/utf8.cc",
        "absl/strings/internal/str_format/arg.cc",
        "absl/strings/internal/str_format/bind.cc",
        "absl/strings/internal/str_format/extension.cc",
        "absl/strings/internal/str_format/float_conversion.cc",
        "absl/strings/internal/str_format/output.cc",
        "absl/strings/internal/str_format/parser.cc",
        "absl/synchronization/internal/create_thread_identity.cc",
        "absl/synchronization/internal/futex_waiter.cc",
        "absl/synchronization/internal/graphcycles.cc",
        "absl/synchronization/internal/kernel_timeout.cc",
        "absl/synchronization/internal/per_thread_sem.cc",
        "absl/synchronization/internal/pthread_waiter.cc",
        "absl/synchronization/internal/waiter_base.cc",
        "absl/synchronization/mutex.cc",
        "absl/time/clock.cc",
        "absl/time/duration.cc",
        "absl/time/time.cc",
        "absl/time/internal/cctz/src/civil_time_detail.cc",
        "absl/time/internal/cctz/src/time_zone_fixed.cc",
        "absl/time/internal/cctz/src/time_zone_format.cc",
        "absl/time/internal/cctz/src/time_zone_if.cc",
        "absl/time/internal/cctz/src/time_zone_impl.cc",
        "absl/time/internal/cctz/src/time_zone_info.cc",
        "absl/time/internal/cctz/src/time_zone_libc.cc",
        "absl/time/internal/cctz/src/time_zone_lookup.cc",
        "absl/time/internal/cctz/src/time_zone_posix.cc",
        "absl/time/internal/cctz/src/zone_info_source.cc",
    };
    mod.addCSourceFiles(.{
        .root = b.path("vendors/abseil"),
        .files = &abseil_sources,
        .flags = cpp_flags,
        .language = .cpp,
    });
    mod.link_libcpp = true;
    if (target.result.os.tag == .macos) {
        if (macos_sdk) |sdk| {
            mod.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
            mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
        mod.linkFramework("CoreFoundation", .{});
    }
}

/// Compile the vendored SQLite amalgamation into `mod`. Flags harden and trim
/// the build: single-threaded (bbr touches the store only on the main thread,
/// design §10), no double-quoted string literals, no runtime extension loading.
fn addSqlite(b: *std.Build, mod: *std.Build.Module) void {
    const sqlite_flags = [_][]const u8{
        "-DSQLITE_THREADSAFE=0",
        "-DSQLITE_DQS=0",
        "-DSQLITE_OMIT_LOAD_EXTENSION",
        "-DSQLITE_OMIT_DEPRECATED",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
    };
    mod.addIncludePath(b.path("vendors/sqlite"));
    mod.addCSourceFile(.{ .file = b.path("vendors/sqlite/sqlite3.c"), .flags = &sqlite_flags });
}
