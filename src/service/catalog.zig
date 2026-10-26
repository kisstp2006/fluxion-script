// SPDX-License-Identifier: BSD-2-Clause

//! Everything a script can call or read, as data: the host's types and what
//! a value of each has, the globals, the hooks, the functions built in, and
//! what the files a script may import declare. What an editor that draws
//! scripts as nodes offers, as `complete` offers it to one that writes them -
//! from the same VM the host sets up, so what the host, or a plugin of its,
//! gives scripts is in it, with nothing said twice.
//!
//! A type is written as a script writes one: `float`, `Entity`, `[int]`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const reflect = @import("fluxion_reflect");

const service = @import("../service.zig");
const Vm = @import("../vm/Vm.zig");
const host = @import("../compile/host.zig");
const types = @import("../compile/types.zig");
const Recorder = @import("../compile/Recorder.zig");
const docs = @import("docs.zig");
const Analysis = @import("Analysis.zig");

pub const Param = struct {
    name: []const u8,
    type: []const u8,
    /// What it is when left out, as written; null where it must be given.
    default: ?[]const u8 = null,
};

/// An annotation of a function's, its arguments as written.
pub const Annotation = Recorder.Annotation;

pub const Member = struct {
    name: []const u8,
    kind: Kind,
    /// A field's type, or what a function gives back: empty for nothing.
    type: []const u8 = "",
    params: []const Param = &.{},
    doc: ?[]const u8 = null,
    /// A function a call waits for: a coroutine, or a host's call that
    /// gives a task.
    waits: bool = false,
    /// What a function's annotations say: `@node("Weather", "cloud")`.
    annotations: []const Annotation = &.{},

    pub const Kind = enum {
        field,
        /// Called on a value: `self` first.
        method,
        /// Called by its name, or its type's: no `self`.
        function,
        signal,
    };

    /// The arguments of the annotation `name`, if it has one.
    pub fn annotation(self: *const Member, name: []const u8) ?[]const []const u8 {
        for (self.annotations) |a| if (std.mem.eql(u8, a.name, name)) return a.args;
        return null;
    }
};

pub const Type = struct {
    name: []const u8,
    doc: ?[]const u8 = null,
    kind: Kind,
    members: []const Member = &.{},
    /// An enum's members.
    values: []const []const u8 = &.{},

    pub const Kind = enum {
        /// One of the host's.
        host,
        @"struct",
        @"enum",
    };
};

/// A value every script has: `app`.
pub const Global = struct {
    name: []const u8,
    type: []const u8,
    doc: ?[]const u8 = null,
};

/// A method the host calls on a struct that declares it: `update`.
pub const Hook = struct {
    name: []const u8,
    params: []const Param = &.{},
    doc: ?[]const u8 = null,
};

/// What a file a script may import declares, or a module built in.
pub const Module = struct {
    /// As `@import` takes it: a file's path, or a built-in's name - `math`.
    path: []const u8,
    types: []const Type = &.{},
    functions: []const Member = &.{},
    /// Its values that are no function: `math.pi`.
    constants: []const Member = &.{},
    /// One of the modules built in, not a file.
    builtin: bool = false,
    /// It does not compile: what it declares may be short of what it says.
    broken: bool = false,
};

pub const Catalog = struct {
    types: []const Type,
    globals: []const Global,
    hooks: []const Hook,
    /// The functions there without an import: `print`, `wait`, `clamp`.
    builtins: []const Member,
    /// What a value built into the language has: a list's `push` and `len`,
    /// a string's `upper`, a vector's `length`, a signal's `connect`. Named
    /// `list`, `map`, `string`, `vec2`, `vec3`, `color`, `quat`, `signal`
    /// and `error`; a type in what they say that the value's own decides is
    /// `any`.
    values: []const Type = &.{},
    /// The modules built in - `math`, `json`, `hash`, `url` - and each file
    /// `options.imports` lists.
    modules: []const Module,

    pub fn typeNamed(self: *const Catalog, name: []const u8) ?*const Type {
        for (self.types) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }
};

/// Everything there is, with what `options` gives scripts, in `arena`.
pub fn catalog(gpa: Allocator, arena: Allocator, options: service.Options) service.Error!Catalog {
    const vm = try service.newVm(gpa, options);
    defer vm.destroy();
    _ = try vm.compileSession();
    const p = &vm.session.?.pool;

    var all_types: std.ArrayList(Type) = .empty;
    for (vm.named_types.keys(), vm.named_types.values()) |name, t| {
        if (t.kind == .@"enum") {
            // As scripts have it: the members' names.
            const members = if (p.enumOf(try host.enumOf(vm, t))) |e| e.members else &.{};
            const values = try arena.alloc([]const u8, members.len);
            for (members, values) |m, *v| v.* = try arena.dupe(u8, m);
            try all_types.append(arena, .{ .name = try arena.dupe(u8, name), .doc = try dupeOr(arena, host.typeDoc(vm, name)), .kind = .@"enum", .values = values });
            continue;
        }
        var members: std.ArrayList(Member) = .empty;
        var each: Each = .{ .vm = vm, .arena = arena, .of = t, .into = &members };
        try host.eachMember(vm, t, &each, Each.add);
        try all_types.append(arena, .{ .name = try arena.dupe(u8, name), .doc = try dupeOr(arena, host.typeDoc(vm, name)), .kind = .host, .members = members.items });
    }

    var globals: std.ArrayList(Global) = .empty;
    var it = vm.global_types.iterator();
    while (it.next()) |entry| {
        try globals.append(arena, .{
            .name = try arena.dupe(u8, entry.key_ptr.*),
            .type = try arena.dupe(u8, p.name(try host.typeOf(vm, entry.value_ptr.*))),
            .doc = try dupeOr(arena, vm.host_docs.get(entry.key_ptr.*)),
        });
    }
    std.mem.sort(Global, globals.items, {}, struct {
        fn less(_: void, a: Global, b: Global) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);

    var hooks: std.ArrayList(Hook) = .empty;
    for (vm.hooks.items) |h| {
        const params = try arena.alloc(Param, h.params.len);
        for (h.params, params) |hp, *into| into.* = .{ .name = try arena.dupe(u8, hp.name), .type = try arena.dupe(u8, p.name(try host.typeOf(vm, hp.type))) };
        try hooks.append(arena, .{ .name = try arena.dupe(u8, h.name), .params = params, .doc = try dupeOr(arena, h.doc) });
    }

    var builtins: std.ArrayList(Member) = .empty;
    for (docs.prelude) |e| try builtins.append(arena, try fromSig(arena, e));

    var values: std.ArrayList(Type) = .empty;
    const value_types = [_]struct { name: []const u8, methods: []const docs.Entry, properties: []const []const u8 }{
        .{ .name = "list", .methods = &docs.list, .properties = &.{"len"} },
        .{ .name = "map", .methods = &docs.map, .properties = &.{"len"} },
        .{ .name = "string", .methods = &docs.string, .properties = &.{"len"} },
        .{ .name = "vec2", .methods = &docs.vector, .properties = &.{ "x", "y" } },
        .{ .name = "vec3", .methods = &docs.vector, .properties = &.{ "x", "y", "z" } },
        .{ .name = "color", .methods = &docs.color, .properties = &.{ "r", "g", "b", "a" } },
        .{ .name = "quat", .methods = &docs.quat, .properties = &.{ "x", "y", "z", "w" } },
        .{ .name = "signal", .methods = &docs.signal, .properties = &.{} },
        .{ .name = "error", .methods = &.{}, .properties = &.{ "name", "message" } },
    };
    for (value_types) |vt| {
        var members: std.ArrayList(Member) = .empty;
        for (vt.properties) |name| if (docs.find(&docs.property, name)) |e| {
            const colon = std.mem.indexOf(u8, e.sig, ": ") orelse continue;
            try members.append(arena, .{ .name = e.name, .kind = .field, .type = e.sig[colon + 2 ..], .doc = e.doc });
        };
        for (vt.methods) |e| {
            var m = try fromSig(arena, e);
            m.kind = .method;
            try members.append(arena, m);
        }
        try values.append(arena, .{ .name = vt.name, .kind = .host, .members = members.items });
    }

    var modules: std.ArrayList(Module) = .empty;
    for ([_][]const u8{ "math", "json", "hash", "url" }) |name| {
        var functions: std.ArrayList(Member) = .empty;
        var constants: std.ArrayList(Member) = .empty;
        for (docs.module(name)) |e| {
            if (std.mem.indexOfScalar(u8, e.sig, '(') != null) {
                try functions.append(arena, try fromSig(arena, e));
            } else if (std.mem.indexOf(u8, e.sig, ": ")) |colon| {
                try constants.append(arena, .{ .name = e.name, .kind = .field, .type = e.sig[colon + 2 ..], .doc = e.doc });
            }
        }
        try modules.append(arena, .{ .path = name, .functions = functions.items, .constants = constants.items, .builtin = true });
    }
    if (options.imports) |imports| if (options.loader) |loader| {
        for (try imports.list(imports.context, arena)) |path| {
            const loaded = loader.load(loader.context, gpa, path, path) catch continue;
            defer gpa.free(loaded.name);
            defer gpa.free(loaded.source);
            try modules.append(arena, try moduleOf(gpa, arena, path, loaded, options));
        }
    };

    return .{ .types = all_types.items, .globals = globals.items, .hooks = hooks.items, .builtins = builtins.items, .values = values.items, .modules = modules.items };
}

fn dupeOr(arena: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |t| try arena.dupe(u8, t) else null;
}

/// Each member of a host's type, as `host.eachMember` finds them.
const Each = struct {
    vm: *Vm,
    arena: Allocator,
    of: *const reflect.Type,
    into: *std.ArrayList(Member),

    fn add(self: *Each, name: []const u8, found: host.Member) Allocator.Error!void {
        const vm = self.vm;
        const a = self.arena;
        const p = &vm.session.?.pool;
        const doc = try dupeOr(a, host.docOf(vm, found));
        switch (found) {
            .field, .declared => {
                if (found == .declared and found.declared.type == .signal) {
                    const params = if (try host.signalSignature(vm, a, found.declared)) |sig| try paramsOf(a, p, sig) else &.{};
                    return self.into.append(a, .{ .name = try a.dupe(u8, name), .kind = .signal, .params = params, .doc = doc });
                }
                const t = try host.memberType(vm, found);
                try self.into.append(a, .{ .name = try a.dupe(u8, name), .kind = .field, .type = try a.dupe(u8, p.name(t)), .doc = doc });
            },
            .method => |m| {
                const sig = try host.signature(vm, a, m);
                const pending = try host.pendingType(vm, m.method);
                const ret = pending orelse sig.ret;
                try self.into.append(a, .{
                    .name = try a.dupe(u8, name),
                    .kind = if (m.method.takesSelf(m.owner) or m.extension) .method else .function,
                    .type = if (ret == .void) "" else try a.dupe(u8, p.name(ret)),
                    .params = try paramsOf(a, p, sig),
                    .doc = doc,
                    .waits = pending != null,
                });
            },
        }
    }
};

/// A signature's parameters, but a Flux method's `self`, which the host's
/// leave out already.
fn paramsOf(arena: Allocator, p: *types.Pool, sig: *const types.Signature) Allocator.Error![]const Param {
    const given = if (sig.has_self and sig.params.len > 0) sig.params[1..] else sig.params;
    const params = try arena.alloc(Param, given.len);
    for (given, params) |sp, *into| into.* = .{
        .name = try arena.dupe(u8, sp.name),
        .type = try arena.dupe(u8, sp.type_text orelse p.name(sp.type)),
        .default = try dupeOr(arena, sp.default_text),
    };
    return params;
}

/// A built-in function from its signature as its docs write it:
/// `clamp(x: float, lo: float, hi: float) float`.
fn fromSig(arena: Allocator, e: docs.Entry) Allocator.Error!Member {
    const open = std.mem.indexOfScalar(u8, e.sig, '(') orelse return .{ .name = e.name, .kind = .function, .doc = e.doc };
    const close = std.mem.lastIndexOfScalar(u8, e.sig, ')') orelse return .{ .name = e.name, .kind = .function, .doc = e.doc };
    var params: std.ArrayList(Param) = .empty;
    var parts = std.mem.splitSequence(u8, e.sig[open + 1 .. close], ", ");
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        const colon = std.mem.indexOf(u8, part, ": ") orelse continue;
        const rest = part[colon + 2 ..];
        const eq = std.mem.indexOf(u8, rest, " = ");
        try params.append(arena, .{
            .name = part[0..colon],
            .type = try concrete(arena, if (eq) |at| rest[0..at] else rest),
            .default = if (eq) |at| rest[at + 3 ..] else null,
        });
    }
    const ret = try concrete(arena, std.mem.trim(u8, e.sig[close + 1 ..], " "));
    return .{
        .name = e.name,
        .kind = .function,
        .type = if (std.mem.eql(u8, ret, "noreturn")) "" else ret,
        .params = params.items,
        .doc = e.doc,
        .waits = std.mem.eql(u8, e.name, "wait"),
    };
}

/// A type as a built-in's docs write it, the parts its receiver decides -
/// `T`, `K`, `V` - as `any`: `[T]` is `[any]`.
fn concrete(arena: Allocator, written: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < written.len) : (i += 1) {
        const c = written[i];
        const alone = (c == 'T' or c == 'K' or c == 'V') and
            (i == 0 or !std.ascii.isAlphanumeric(written[i - 1])) and
            (i + 1 == written.len or !std.ascii.isAlphanumeric(written[i + 1]));
        if (alone) try out.appendSlice(arena, "any") else try out.append(arena, c);
    }
    return out.items;
}

/// What the file `path` declares: its functions, and its structs and enums
/// with theirs.
fn moduleOf(gpa: Allocator, arena: Allocator, path: []const u8, loaded: Vm.Loader.Loaded, options: service.Options) service.Error!Module {
    const a = try Analysis.init(gpa, loaded.name, loaded.source, options);
    defer a.deinit();
    const p = a.pool();
    var functions: std.ArrayList(Member) = .empty;
    var found_types: std.ArrayList(Type) = .empty;
    const decls = a.recorder.decls.items;
    for (decls, 0..) |d, i| {
        if (d.at.file != a.file or d.parent != null) continue;
        switch (d.kind) {
            .function => if (p.signatureOf(d.type)) |sig| try functions.append(arena, try fnMember(arena, p, d, sig, .function)),
            .@"struct", .@"enum" => {
                var members: std.ArrayList(Member) = .empty;
                var values: std.ArrayList([]const u8) = .empty;
                for (decls) |m| {
                    if (m.parent != @as(?u32, @intCast(i))) continue;
                    switch (m.kind) {
                        .field => try members.append(arena, .{ .name = try arena.dupe(u8, m.name), .kind = .field, .type = try arena.dupe(u8, p.name(m.type)), .doc = try dupeOr(arena, m.doc) }),
                        .signal => try members.append(arena, .{ .name = try arena.dupe(u8, m.name), .kind = .signal, .doc = try dupeOr(arena, m.doc) }),
                        .method => if (p.signatureOf(m.type)) |sig| try members.append(arena, try fnMember(arena, p, m, sig, if (sig.has_self) .method else .function)),
                        .enum_member => try values.append(arena, try arena.dupe(u8, m.name)),
                        else => {},
                    }
                }
                try found_types.append(arena, .{
                    .name = try arena.dupe(u8, d.name),
                    .doc = try dupeOr(arena, d.doc),
                    .kind = if (d.kind == .@"enum") .@"enum" else .@"struct",
                    .members = members.items,
                    .values = values.items,
                });
            },
            else => {},
        }
    }
    var broken = false;
    for (a.diagnostics.items.items) |*diagnostic| if (diagnostic.severity == .@"error" and a.isHere(diagnostic)) {
        broken = true;
    };
    return .{ .path = try arena.dupe(u8, path), .types = found_types.items, .functions = functions.items, .broken = broken };
}

fn fnMember(arena: Allocator, p: *types.Pool, d: Recorder.Decl, sig: *const types.Signature, kind: Member.Kind) Allocator.Error!Member {
    const annotations = try arena.alloc(Annotation, d.annotations.len);
    for (d.annotations, annotations) |an, *into| {
        const args = try arena.alloc([]const u8, an.args.len);
        for (an.args, args) |arg, *x| x.* = try arena.dupe(u8, arg);
        into.* = .{ .name = try arena.dupe(u8, an.name), .args = args };
    }
    return .{
        .name = try arena.dupe(u8, d.name),
        .kind = kind,
        .type = if (sig.ret == .void) "" else try arena.dupe(u8, p.name(sig.ret)),
        .params = try paramsOf(arena, p, sig),
        .doc = try dupeOr(arena, d.doc),
        .waits = sig.coroutine,
        .annotations = annotations,
    };
}
