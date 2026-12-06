// SPDX-License-Identifier: BSD-2-Clause

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = scriptModule(b, target, optimize);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fluxion_script", .module = mod }},
    });
    const cli = b.addExecutable(.{ .name = "flux", .root_module = cli_mod });
    b.installArtifact(cli);

    const run_cli = b.addRunArtifact(cli);
    run_cli.step.dependOn(b.getInstallStep());
    run_cli.addPassthruArgs();
    b.step("run", "Run the flux command line: zig build run -- run file.flux").dependOn(&run_cli.step);

    // The C library: `zig build` installs it with its header, for a program
    // written in C or C++ to link.
    const lib = b.addLibrary(.{
        .name = "fluxion_script",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.addWriteFiles().add("fluxion_script_c.zig",
                \\comptime {
                \\    _ = @import("fluxion_script").c;
                \\}
            ),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "fluxion_script", .module = mod }},
        }),
    });
    lib.installHeadersDirectory(b.path("include"), "", .{});
    b.installArtifact(lib);

    // The embedding examples: a Zig host on the module, a C host on the
    // library and its header.
    const examples = b.step("examples", "Build the embedding examples");
    const embed = b.addExecutable(.{
        .name = "embed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/embed/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "fluxion_script", .module = mod }},
        }),
    });
    examples.dependOn(&b.addInstallArtifact(embed, .{}).step);
    b.step("example-embed", "Run the Zig embedding example").dependOn(&b.addRunArtifact(embed).step);

    const embed_c_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    embed_c_mod.addCSourceFile(.{ .file = b.path("examples/embed/main.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    embed_c_mod.addIncludePath(b.path("include"));
    embed_c_mod.linkLibrary(lib);
    const embed_c = b.addExecutable(.{ .name = "embed-c", .root_module = embed_c_mod });
    examples.dependOn(&b.addInstallArtifact(embed_c, .{}).step);
    b.step("example-embed-c", "Run the C embedding example").dependOn(&b.addRunArtifact(embed_c).step);

    // Broken sources by the thousand: `zig build fuzz -- [rounds] [seed]`.
    const fuzz = b.addExecutable(.{
        .name = "fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "fluxion_script", .module = mod }},
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz);
    run_fuzz.setCwd(b.path("."));
    run_fuzz.addPassthruArgs();
    b.step("fuzz", "Compile and run broken sources until something crashes").dependOn(&run_fuzz.step);

    // zig build bench [-- --out script.json]: the programs in `bench`,
    // compiled and run in-process and timed apart. Always optimised, the
    // library too: a debug build's timings say nothing.
    {
        const bench_optimize: std.lang.Optimize = if (optimize == .debug) .fast else optimize;
        const bench = b.addExecutable(.{
            .name = "fluxion-script-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/bench.zig"),
                .target = target,
                .optimize = bench_optimize,
                .imports = &.{.{ .name = "fluxion_script", .module = scriptModule(b, target, bench_optimize) }},
            }),
        });
        const run_bench = b.addRunArtifact(bench);
        run_bench.addArg("--dir");
        run_bench.addDirectoryArg(b.path("bench"));
        run_bench.addPassthruArgs();
        b.step("bench", "Compile and run the programs in bench/, timed apart").dependOn(&run_bench.step);
    }

    const test_step = b.step("test", "Run the test suite");
    // The examples compile with the tests, so they cannot fall behind.
    test_step.dependOn(&embed.step);
    test_step.dependOn(&embed_c.step);

    // The mini IDE, and Flux in fluxion-code's editor (`src/code.zig`, which a program that wants it
    // builds from this file with fluxion-code), need the window, the interface and the editor
    // libraries. They are in `fluxion-examples`, above all of those.
    const suite = b.addTest(.{ .name = "fluxion-script-tests", .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(suite).step);

    const scripts = b.addTest(.{
        .name = "fluxion-script-script-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/scripts.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "fluxion_script", .module = mod }},
        }),
    });
    const run_scripts = b.addRunArtifact(scripts);
    run_scripts.setCwd(b.path("tests"));
    test_step.dependOn(&run_scripts.step);

    const c_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "fluxion_script", .module = mod }},
    });
    c_test_mod.addIncludePath(b.path("include"));
    c_test_mod.addCSourceFiles(.{
        .root = b.path("tests/c"),
        .files = &.{"api.c"},
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "fluxion-script-c-tests", .root_module = c_test_mod })).step);
}

fn scriptModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const text = b.dependency("fluxion_text", .{ .target = target, .optimize = optimize });
    const hash = b.dependency("fluxion_hash", .{ .target = target, .optimize = optimize });
    const json = b.dependency("fluxion_json", .{ .target = target, .optimize = optimize });
    const reflect = b.dependency("fluxion_reflect", .{ .target = target, .optimize = optimize });
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "fluxion_text", .module = text.module("fluxion_text") },
            .{ .name = "fluxion_hash", .module = hash.module("fluxion_hash") },
            .{ .name = "fluxion_json", .module = json.module("fluxion_json") },
            .{ .name = "fluxion_reflect", .module = reflect.module("fluxion_reflect") },
        },
    };
    if (b.modules.get("fluxion_script") == null) return b.addModule("fluxion_script", options);
    return b.createModule(options);
}
