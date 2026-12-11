//! lattice: a custom-drawn, retained-mode GUI library.
//!
//! Apps depend on the `lattice` module:
//!
//!     const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize });
//!     exe.root_module.addImport("lattice", lattice.module("lattice"));
//!
//! Windows apps should also embed `res/app.manifest` (per-monitor DPI awareness) and set
//! `exe.subsystem = .windows`; see the examples below.
//!
//! SVG support (thumbnails, an SVG view) is the optional `lattice_svg` module, built on
//! qwire. Ask for it with the `svg` option; only then is qwire fetched and built:
//!
//!     const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize, .svg = true });
//!     exe.root_module.addImport("lattice_svg", lattice.module("lattice_svg"));

const std = @import("std");

pub const Backend = enum { auto, win32, headless };

const examples = [_][]const u8{ "hello", "counter", "widgets", "inputs", "gallery", "grid_million", "tiles" };
/// Examples that need lattice_svg (built only with `-Dsvg`, the default in this repository).
const svg_examples = [_][]const u8{"svg_gallery"};
/// Examples that use SQLite (built only with `-Dsqlite`, the default in this repository).
const sqlite_examples = [_][]const u8{ "ledger_inspector", "ledger_tree" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});
    const backend_opt = b.option(Backend, "backend", "Platform backend (default: auto, from the target OS)") orelse .auto;

    const backend = resolve(backend_opt, target.result.os.tag);
    const lattice = addLattice(b, "lattice", target, optimize, backend, true);
    // On by default when building lattice itself, off when lattice is someone's dependency.
    const svg_opt = b.option(bool, "svg", "Build the lattice_svg module (SVG through qwire; Windows only)") orelse b.isRoot();
    const lattice_svg: ?*std.Build.Module = if (svg_opt and backend == .win32) blk: {
        const q = b.lazyDependency("qwire", .{ .target = target, .optimize = optimize }) orelse break :blk null;
        break :blk b.addModule("lattice_svg", .{
            .root_source_file = b.path("src/svg/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lattice", .module = lattice },
                .{ .name = "qwire_svg", .module = q.module("svg") },
                .{ .name = "qwire_win", .module = q.module("win") },
            },
        });
    } else null;

    const sqlite_opt = b.option(bool, "sqlite", "Build the SQLite ledger examples and store tests") orelse b.isRoot();
    const sqlite_dep: ?*std.Build.Dependency = if (sqlite_opt) b.lazyDependency("sqlite", .{}) else null;
    const ledger_mod: ?*std.Build.Module = if (sqlite_dep) |dep| addLedger(b, dep, lattice, target, optimize) else null;

    // ------------------------------------------------------------ examples
    inline for (examples) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "lattice", .module = lattice }},
        });
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = mod,
            .win32_manifest = if (target.result.os.tag == .windows) b.path("res/app.manifest") else null,
        });
        if (target.result.os.tag == .windows) exe.subsystem = .windows;
        const install = b.addInstallArtifact(exe, .{});
        b.getInstallStep().dependOn(&install.step);

        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        run.addPassthruArgs();
        b.step("run-" ++ name, "Run the " ++ name ++ " example").dependOn(&run.step);
    }

    if (lattice_svg) |svg| inline for (svg_examples) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "lattice", .module = lattice }, .{ .name = "lattice_svg", .module = svg } },
        });
        const exe = b.addExecutable(.{ .name = name, .root_module = mod, .win32_manifest = b.path("res/app.manifest") });
        exe.subsystem = .windows;
        const install = b.addInstallArtifact(exe, .{});
        b.getInstallStep().dependOn(&install.step);
        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        run.addPassthruArgs();
        b.step("run-" ++ name, "Run the " ++ name ++ " example").dependOn(&run.step);
    };

    if (ledger_mod) |ledger| inline for (sqlite_examples) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "lattice", .module = lattice }, .{ .name = "ledger", .module = ledger } },
        });
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = mod,
            .win32_manifest = if (target.result.os.tag == .windows) b.path("res/app.manifest") else null,
        });
        if (target.result.os.tag == .windows) exe.subsystem = .windows;
        const install = b.addInstallArtifact(exe, .{});
        b.getInstallStep().dependOn(&install.step);
        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        run.addPassthruArgs();
        b.step("run-" ++ name, "Run the " ++ name ++ " example").dependOn(&run.step);
    };

    // Large ledger databases for testing the examples at scale, e.g.
    // `zig build gen-ledger -- 100k` writes ledger-100k.db. Always ReleaseFast: SQLite
    // built for Debug inserts a million rows several times slower.
    if (sqlite_dep) |dep| {
        const fast_lattice = addLattice(b, "lattice-gen", target, .fast, .headless, false);
        const exe = b.addExecutable(.{
            .name = "ledger_gen",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/ledger_gen.zig"),
                .target = target,
                .optimize = .fast,
                .imports = &.{.{ .name = "ledger", .module = addLedger(b, dep, fast_lattice, target, .fast) }},
            }),
        });
        const install = b.addInstallArtifact(exe, .{});
        b.getInstallStep().dependOn(&install.step);
        const run = b.addRunArtifact(exe);
        run.step.dependOn(&install.step);
        run.addPassthruArgs();
        b.step("gen-ledger", "Write a large ledger database: zig build gen-ledger -- 100k").dependOn(&run.step);
    }

    // ------------------------------------------------------------ API reference
    // `zig build docs` writes the generated reference to zig-out/docs (open index.html
    // through a local web server, e.g. `python -m http.server -d zig-out/docs`).
    const docs_obj = b.addObject(.{ .name = "lattice", .root_module = lattice });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_obj.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the API reference into zig-out/docs").dependOn(&install_docs.step);

    // ------------------------------------------------------------ benchmarks
    // Always ReleaseFast and headless: they time the library's own work, not the GPU.
    const bench_lib = addLattice(b, "lattice-bench", target, .fast, .headless, false);
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{.{ .name = "lattice", .module = bench_lib }},
        }),
    });
    b.step("bench", "Time grid sorting, grouping and painting (ReleaseFast)").dependOn(&b.addRunArtifact(bench).step);

    // ------------------------------------------------------------ tests
    // The platform-free code runs against the headless backend; the win32 backend's own
    // tests (binding layouts, DirectWrite text) run when targeting Windows.
    const test_step = b.step("test", "Run unit tests");
    const headless = addLattice(b, "lattice-headless", target, optimize, .headless, false);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = headless })).step);
    // The platform-free tests again, optimized with safety checks kept (ReleaseSafe): code
    // that only goes wrong once optimized, such as overflow the debug build happens to
    // avoid, still trips a check instead of corrupting memory silently.
    if (optimize != .safe) {
        const safe = addLattice(b, "lattice-headless-safe", target, .safe, .headless, false);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = safe, .name = "test-release-safe" })).step);
    }
    if (target.result.os.tag == .windows) {
        const win = addLattice(b, "lattice-win32", target, optimize, .win32, false);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = win })).step);
    }
    if (lattice_svg) |svg| test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = svg, .name = "test-svg" })).step);
    if (ledger_mod) |ledger| test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ledger, .name = "test-sqlite" })).step);
}

fn resolve(opt: Backend, os: std.Target.Os.Tag) Backend {
    if (opt != .auto) return opt;
    return switch (os) {
        .windows => .win32,
        else => .headless, // until the macOS and Linux backends exist
    };
}

fn addLedger(
    b: *std.Build,
    sqlite_dep: *std.Build.Dependency,
    lattice: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("examples/ledger/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "lattice", .module = lattice }},
    });
    mod.addIncludePath(sqlite_dep.path("sqlite-amalgamation-3550000"));
    mod.addCSourceFile(.{
        .file = sqlite_dep.path("sqlite-amalgamation-3550000/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_OMIT_DEPRECATED",
        },
    });
    return mod;
}

fn addLattice(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    backend: Backend,
    public: bool,
) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption(Backend, "backend", backend);
    const args: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    const mod = if (public) b.addModule(name, args) else b.createModule(args);
    mod.addOptions("lattice_options", opts);
    if (backend == .win32) {
        for ([_][]const u8{ "kernel32", "user32", "advapi32", "ole32", "dwmapi", "d3d11", "dxgi", "d2d1", "dwrite", "imm32", "shell32", "shcore", "oleaut32", "uiautomationcore" }) |lib| {
            mod.linkSystemLibrary(lib, .{});
        }
    }
    return mod;
}
