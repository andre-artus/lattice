//! lattice: a custom-drawn, retained-mode GUI library.
//!
//! Apps depend on the `lattice` module:
//!
//!     const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize });
//!     exe.root_module.addImport("lattice", lattice.module("lattice"));
//!
//! Windows apps should also embed `res/app.manifest` (per-monitor DPI awareness) and set
//! `exe.subsystem = .windows`; see the examples below.

const std = @import("std");

pub const Backend = enum { auto, win32, headless };

const examples = [_][]const u8{ "hello", "counter", "widgets", "inputs", "gallery", "grid_million", "tiles" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});
    const backend_opt = b.option(Backend, "backend", "Platform backend (default: auto, from the target OS)") orelse .auto;

    const lattice = addLattice(b, "lattice", target, optimize, resolve(backend_opt, target.result.os.tag), true);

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
}

fn resolve(opt: Backend, os: std.Target.Os.Tag) Backend {
    if (opt != .auto) return opt;
    return switch (os) {
        .windows => .win32,
        else => .headless, // until the macOS and Linux backends exist
    };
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
        for ([_][]const u8{ "kernel32", "user32", "advapi32", "ole32", "dwmapi", "d3d11", "dxgi", "d2d1", "dwrite", "imm32", "shcore", "oleaut32", "uiautomationcore" }) |lib| {
            mod.linkSystemLibrary(lib, .{});
        }
    }
    return mod;
}
