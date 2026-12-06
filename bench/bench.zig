// SPDX-License-Identifier: BSD-2-Clause

//! The programs in this folder, compiled and run in-process and timed apart:
//! what `compare.sh` races against Lua and Python, here without starting a
//! process each time and with the compile on its own.
//!
//!   zig build bench                              timings, printed
//!   zig build bench -- --out script.json         and written as fluxion-bench-v1
//!   zig build bench -- --only fib                the cases whose name has "fib" in it
//!
//! Each `compile-*` operation is one `Vm.compile` of the file in a VM made
//! for it, and each `run-*` one `Vm.run` of the module compiled - the VM's
//! making, the compiling and the VM's going are outside the clock. What the
//! programs print goes nowhere. Besides the files, a source of two thousand
//! functions is made here, the same every time, for a compile big enough to
//! see, and the compiled image of it read back, which is what a game ships.

const std = @import("std");
const builtin = @import("builtin");
const flux = @import("fluxion_script");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Each round runs an operation enough times to take at least this long.
const min_round_ns = 30 * std.time.ns_per_ms;
const max_rounds = 64;

const programs = [_][]const u8{ "fib", "loop", "nbody", "trees", "strings", "particles" };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var dir: []const u8 = "bench";
    var out_path: ?[]const u8 = null;
    var rounds: usize = 9;
    var only: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--out")) {
            out_path = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--dir")) {
            dir = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--only")) {
            only = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--rounds")) {
            rounds = std.math.clamp(try std.fmt.parseInt(usize, value, 10), 1, max_rounds);
            i += 1;
        } else if (std.mem.eql(u8, a, "--quick")) {
            rounds = 5;
        } else {
            std.debug.print("unknown argument: {s}\n", .{a});
            return error.BadArgument;
        }
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var bench: Bench = .{ .arena = arena, .io = io, .rounds = rounds, .only = only, .out = out };
    try bench.header();

    for (programs) |program| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}.flux", .{ dir, program });
        const source = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        const name = try std.fmt.allocPrint(arena, "{s}.flux", .{program});

        const compile_case = try std.fmt.allocPrint(arena, "compile-{s}", .{program});
        var compile: Compile = .{ .gpa = gpa, .name = name, .source = source };
        if (try bench.measureTimed(compile_case, &compile)) |t| {
            try bench.add(compile_case, t, source.len, "\"source_bytes\": {d}, \"mb_s\": {d:.2}", .{ source.len, mbPerSecond(source.len, t) });
        }
        const run_case = try std.fmt.allocPrint(arena, "run-{s}", .{program});
        var run: Run = .{ .gpa = gpa, .name = name, .source = source };
        if (try bench.measureTimed(run_case, &run)) |t| {
            try bench.add(run_case, t, 0, "\"output_bytes\": {d}", .{run.printed});
        }
    }

    // ------------------------------------------------------------- a big file
    {
        const source = try generated(arena, 2000);
        const name = "generated.flux";
        var compile: Compile = .{ .gpa = gpa, .name = name, .source = source };
        if (try bench.measureTimed("compile-generated-2000-fns", &compile)) |t| {
            try bench.add("compile-generated-2000-fns", t, source.len, "\"functions\": 2000, \"source_bytes\": {d}, \"mb_s\": {d:.2}, \"ns_per_function\": {d:.0}", .{
                source.len, mbPerSecond(source.len, t), per(t.ns_median, 2000),
            });
        }

        // Saved as an image, and the image read into a new VM.
        const vm = try flux.Vm.create(gpa, .{});
        defer vm.destroy();
        const module = try compileOrSay(vm, name, source);
        const saved = try vm.saveCompiled(module, arena, .{});
        var load: Compile = .{ .gpa = gpa, .name = name, .source = saved };
        if (try bench.measureTimed("load-image-generated-2000-fns", &load)) |t| {
            try bench.add("load-image-generated-2000-fns", t, saved.len, "\"functions\": 2000, \"image_bytes\": {d}, \"mb_s\": {d:.2}", .{ saved.len, mbPerSecond(saved.len, t) });
        }
    }

    if (out_path) |path| try bench.writeJson(gpa, path, "script");
}

// -------------------------------------------------------------------------
// The operations: each says how long its own part took
// -------------------------------------------------------------------------

fn compileOrSay(vm: *flux.Vm, name: []const u8, source: []const u8) !*flux.object.Module {
    return vm.compile(name, source) catch |err| {
        if (err == error.CompileFailed) {
            var buffer: [1024]u8 = undefined;
            var stderr = std.debug.lockStderr(&buffer);
            defer std.debug.unlockStderr();
            vm.writeDiagnostics(&stderr.file_writer.interface, .{}) catch {};
            stderr.file_writer.interface.flush() catch {};
        }
        return err;
    };
}

const Compile = struct {
    gpa: Allocator,
    name: []const u8,
    source: []const u8,

    fn run(self: *Compile, io: Io) !u64 {
        const vm = try flux.Vm.create(self.gpa, .{});
        defer vm.destroy();
        const start = Io.Timestamp.now(io, .awake);
        const module = try compileOrSay(vm, self.name, self.source);
        const took = nanosSince(io, start);
        std.mem.doNotOptimizeAway(module);
        return took;
    }
};

const Run = struct {
    gpa: Allocator,
    name: []const u8,
    source: []const u8,
    printed: u64 = 0,

    fn run(self: *Run, io: Io) !u64 {
        var sink_buffer: [256]u8 = undefined;
        var sink: Io.Writer.Discarding = .init(&sink_buffer);
        const vm = try flux.Vm.create(self.gpa, .{ .out = &sink.writer, .io = io });
        defer vm.destroy();
        const module = try compileOrSay(vm, self.name, self.source);
        const start = Io.Timestamp.now(io, .awake);
        try vm.run(module);
        const took = nanosSince(io, start);
        try sink.writer.flush();
        self.printed = sink.fullCount();
        return took;
    }
};

/// `count` functions of loops, arithmetic, branches, locals and calls to
/// the one before, and a line that calls the last.
fn generated(arena: Allocator, count: usize) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    var prng = std.Random.DefaultPrng.init(0x5C_121_5EED);
    const random = prng.random();
    try s.appendSlice(arena, "struct Point {\n    var x: float = 0;\n    var y: float = 0;\n}\n");
    try s.appendSlice(arena, "fn f0(a: int, b: float) float {\n    return float(a) * b;\n}\n");
    for (1..count) |k| {
        const step = random.uintLessThan(u32, 9) + 1;
        const limit = random.uintLessThan(u32, 900) + 100;
        try s.print(arena,
            \\fn f{d}(a: int, b: float) float {{
            \\    var total = 0.0;
            \\    var p = Point{{ .x = b, .y = float(a) }};
            \\    for (0..a) |i| {{
            \\        total += float(i * {d}) * b + p.x - p.y;
            \\        if (total > {d}.0) {{
            \\            total = total / 2.0;
            \\        }} else if (i % 3 == 0) {{
            \\            p.x += 1.5;
            \\        }}
            \\    }}
            \\    const rest = f{d}(a - 1, b * 0.5);
            \\    return total + rest;
            \\}}
            \\
        , .{ k, step, limit, k - 1 });
    }
    try s.print(arena, "print(f{d}(3, 1.25));\n", .{count - 1});
    return s.items;
}

fn mbPerSecond(bytes: usize, t: Timing) f64 {
    return @as(f64, @floatFromInt(bytes)) / (@as(f64, @floatFromInt(@max(t.ns_median, 1))) / std.time.ns_per_s) / 1e6;
}


// -------------------------------------------------------------------------
// Timing and the fluxion-bench-v1 file
// -------------------------------------------------------------------------

const Timing = struct { ns_median: u64, ns_p95: u64, iters: u64 };

const Result = struct {
    case: []const u8,
    timing: Timing,
    bytes: u64,
    /// More figures, as JSON members without the braces.
    extra: []const u8,
};

fn per(ns: u64, n: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(@max(n, 1)));
}

fn spreadPct(t: Timing) f64 {
    if (t.ns_median == 0) return 0;
    return 100 * (@as(f64, @floatFromInt(t.ns_p95)) - @as(f64, @floatFromInt(t.ns_median))) / @as(f64, @floatFromInt(t.ns_median));
}

fn nanosSince(io: Io, start: Io.Timestamp) u64 {
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));
    return @intCast(elapsed.nanoseconds);
}

const Bench = struct {
    arena: Allocator,
    io: Io,
    rounds: usize,
    only: ?[]const u8,
    out: *Io.Writer,
    results: std.ArrayList(Result) = .empty,

    fn header(self: *Bench) !void {
        try self.out.print("{s:<46}{s:>12}{s:>12}{s:>8}\n", .{ "case", "median", "p95", "spread" });
        try self.out.flush();
    }

    /// Whether `--only` leaves the case in.
    fn wants(self: *const Bench, name: []const u8) bool {
        const o = self.only orelse return true;
        return std.mem.indexOf(u8, name, o) != null;
    }

    /// Times `op.run()`: once to warm up, once to see how many make a round
    /// of `min_round_ns`, then `rounds` rounds of that many. Null when
    /// `--only` leaves the case out.
    fn measure(self: *Bench, name: []const u8, op: anytype) !?Timing {
        if (!self.wants(name)) return null;
        try op.run();
        const start = Io.Timestamp.now(self.io, .awake);
        try op.run();
        const once = @max(nanosSince(self.io, start), 1);
        const reps: u64 = @max(1, (min_round_ns + once - 1) / once);

        var samples: [max_rounds]u64 = undefined;
        for (samples[0..self.rounds]) |*sample| {
            const t = Io.Timestamp.now(self.io, .awake);
            for (0..reps) |_| try op.run();
            sample.* = nanosSince(self.io, t) / reps;
        }
        const s = samples[0..self.rounds];
        std.mem.sort(u64, s, {}, std.sort.asc(u64));
        const p95_index = @min(s.len - 1, (s.len * 95 + 99) / 100 - 1);
        return .{ .ns_median = s[s.len / 2], .ns_p95 = s[p95_index], .iters = reps * self.rounds };
    }

    /// As `measure`, for an operation that keeps its own clock round the
    /// part being timed: `op.run(io)` says how many nanoseconds that took.
    fn measureTimed(self: *Bench, name: []const u8, op: anytype) !?Timing {
        if (!self.wants(name)) return null;
        _ = try op.run(self.io);
        const once = @max(try op.run(self.io), 1);
        const reps: u64 = @max(1, (min_round_ns + once - 1) / once);

        var samples: [max_rounds]u64 = undefined;
        for (samples[0..self.rounds]) |*sample| {
            var total: u64 = 0;
            for (0..reps) |_| total += try op.run(self.io);
            sample.* = total / reps;
        }
        const s = samples[0..self.rounds];
        std.mem.sort(u64, s, {}, std.sort.asc(u64));
        const p95_index = @min(s.len - 1, (s.len * 95 + 99) / 100 - 1);
        return .{ .ns_median = s[s.len / 2], .ns_p95 = s[p95_index], .iters = reps * self.rounds };
    }

    fn add(self: *Bench, name: []const u8, t: Timing, bytes: u64, comptime extra_fmt: []const u8, extra_args: anytype) !void {
        const extra = try std.fmt.allocPrint(self.arena, extra_fmt, extra_args);
        try self.results.append(self.arena, .{ .case = name, .timing = t, .bytes = bytes, .extra = extra });
        try self.out.print("{s:<46}{d:>9.3} ms{d:>9.3} ms{d:>7.1}%  {s}\n", .{
            name, @as(f64, @floatFromInt(t.ns_median)) / 1e6, @as(f64, @floatFromInt(t.ns_p95)) / 1e6, spreadPct(t), extra,
        });
        try self.out.flush();
    }

    fn skip(self: *Bench, name: []const u8, why: []const u8) !void {
        try self.out.print("{s:<46} skipped: {s}\n", .{ name, why });
    }

    fn writeJson(self: *Bench, gpa: Allocator, path: []const u8, lib: []const u8) !void {
        var j: Io.Writer.Allocating = .init(gpa);
        defer j.deinit();
        const w = &j.writer;
        try w.print("{{\"schema\": \"fluxion-bench-v1\", \"lib\": \"{s}\", \"machine\": {{\"cpu\": \"{s}\", \"arch\": \"{s}\", \"os\": \"{s}\"}}, \"optimize\": \"{s}\", \"rounds\": {d},\n \"results\": [\n", .{
            lib, builtin.cpu.model.name, @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), self.rounds,
        });
        for (self.results.items, 0..) |r, k| {
            try w.print("  {{\"lib\": \"{s}\", \"case\": \"{s}\", \"better\": \"lower\", \"ns_median\": {d}, \"ns_p95\": {d}, \"bytes\": {d}, \"iters\": {d}, \"extra\": {{\"spread_pct\": {d:.2}{s}{s}}}}}{s}\n", .{
                lib,                     r.case, r.timing.ns_median, r.timing.ns_p95, r.bytes, r.timing.iters, spreadPct(r.timing),
                if (r.extra.len > 0) ", " else "", r.extra, if (k + 1 < self.results.items.len) "," else "",
            });
        }
        try w.writeAll(" ]}\n");
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = j.written() });
        try self.out.print("wrote {s}\n", .{path});
    }
};
