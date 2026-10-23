// SPDX-License-Identifier: BSD-2-Clause

//! What could be typed at the cursor, and the signature of the call whose
//! arguments it is among. Each compiles the file again, with the word at
//! the cursor replaced by `Recorder.placeholder`: where the compiler finds
//! it, it records what could stand there - what is in scope, the members of
//! the value before the `.`, the members of the enum the place wants.
//!
//! Everything given back is copied into the arena given, since the compile
//! it came from is gone when these return.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const diag = @import("../diag.zig");
const token = @import("../syntax/token.zig");
const Compiler = @import("../compile/Compiler.zig");
const Recorder = Compiler.Recorder;
const builtins = @import("../compile/builtins.zig");
const types = @import("../compile/types.zig");
const Type = types.Type;
const service = @import("../service.zig");
const Kind = service.Kind;
const color_names = @import("../lib/color_names.zig");
const Analysis = @import("Analysis.zig");
const cursor = @import("cursor.zig");
const docs = @import("docs.zig");
const imports = @import("imports.zig");
const host = @import("../compile/host.zig");
const reflect = @import("fluxion_reflect");

pub const Item = struct {
    label: []const u8,
    kind: Kind,
    /// Its type, or how it is declared.
    detail: []const u8 = "",
    doc: ?[]const u8 = null,
    /// Offered first when lower: the locals, then what the value or the
    /// module has, then the prelude, then the keywords.
    rank: u8 = 0,
    /// A colour's name offered: the colour, 0xRRGGBB.
    color: ?u24 = null,
    /// What is put in place of the word, when it is not `label`: a whole
    /// method, header and body, for one the host calls.
    insert: ?[]const u8 = null,
    /// Where in `insert` the cursor goes then.
    caret: ?u32 = null,
    /// Text put in before the word too: the import of the file a name is
    /// from, at the top of this one.
    also: ?Also = null,
};

pub const Also = struct {
    /// Where it goes: before `Completions.start`.
    at: u32,
    text: []const u8,
};

pub const Completions = struct {
    items: []const Item,
    /// The word at the cursor, which a completion replaces.
    start: u32,
    end: u32,
};

/// What could be typed at `offset` in `source`, the file `name`.
pub fn complete(gpa: Allocator, arena: Allocator, name: []const u8, source: []const u8, offset: u32, options: service.Options) service.Error!Completions {
    if (try imports.importString(gpa, source, offset)) |at| return importable(gpa, arena, name, at, options);
    if (try cursor.stringArgument(gpa, source, offset)) |at| {
        // Inside `color("`: the colours' names.
        if (at.receiver == null and at.arg == 0 and std.mem.eql(u8, at.callee, "color")) {
            const items = try arena.alloc(Item, color_names.names.len);
            for (color_names.names, items) |n, *it| it.* = .{
                .label = n.name,
                .kind = .constant,
                .detail = try arena.print("#{X:0>6}", .{n.rgb}),
                .color = n.rgb,
            };
            return .{ .items = items, .start = at.start, .end = at.end };
        }
        // Inside the quotes of a string a call takes: what the host says it
        // may say, told whose call it is.
        if (options.strings) |strings| {
            var argument = at;
            argument.known = try knownCall(gpa, arena, name, source, at, options);
            const values = try strings.values(strings.context, arena, argument);
            const items = try arena.alloc(Item, values.len);
            for (values, items) |value, *it| it.* = .{
                .label = try arena.dupe(u8, value.label),
                .kind = .enum_member,
                .detail = try arena.dupe(u8, value.detail),
                .doc = if (value.doc) |d| try arena.dupe(u8, d) else null,
            };
            return .{ .items = items, .start = at.start, .end = at.end };
        }
    }
    const ctx = try cursor.at(gpa, source, offset);
    var list: std.ArrayList(Item) = .empty;
    var out: Completions = .{ .items = &.{}, .start = ctx.start, .end = ctx.end };
    switch (ctx.kind) {
        .none => return out,
        .builtin => {
            for (docs.annotations) |e| try list.append(arena, .{ .label = e.name, .kind = .annotation, .detail = e.sig, .doc = e.doc });
            const vm = try service.newVm(gpa, options);
            defer vm.destroy();
            for (vm.annotations.items) |e| try list.append(arena, .{
                .label = try arena.dupe(u8, e.name),
                .kind = .annotation,
                .detail = try arena.dupe(u8, e.sig),
                .doc = try arena.dupe(u8, e.doc),
            });
            out.items = list.items;
            return out;
        },
        .method_name, .struct_member => {
            if (ctx.kind == .method_name) out.start = ctx.decl_start;
            try hooks(gpa, arena, source, ctx, options, &list);
            if (ctx.kind == .struct_member) for ([_][]const u8{ "fn", "var", "const", "signal" }) |k| try list.append(arena, .{ .label = k, .kind = .keyword, .rank = 1 });
            out.items = list.items;
            return out;
        },
        else => {},
    }
    const text = try cursor.rewrite(gpa, source, ctx);
    defer gpa.free(text);
    const a = try Analysis.create(gpa, name, text, options, true);
    defer a.deinit();
    var add: Adder = .{ .a = a, .arena = arena, .list = &list };
    if (a.recorder.completion) |c| switch (c) {
        .scope => |items| {
            // Where a member of an enum is wanted, its members before
            // everything else, as the place takes them: `.windowed`.
            try add.wantedMembers(a.recorder.wanted);
            for (items) |it| try add.item(it, if (it.local) 0 else if (it.kind == .builtin_function) 2 else 1);
            try add.keywords();
            if (ctx.kind == .name and ctx.end > ctx.start) try elsewhere(gpa, arena, name, source, options, &list);
        },
        .members => |t| try add.members(t),
        .statics => |t| try add.statics(t),
        .enum_members => |t| try add.enumMembers(t),
        .fields => |f| try add.fields(f.of, f.given),
        .types => |items| {
            // After `x is`, the types `x` may be before the rest.
            for (items) |it| try add.item(it, if (add.mayBe(a.recorder.tested, it.type)) 0 else 1);
            for (docs.types) |e| try add.push(e.name, .builtin_type, "", e.doc, 2);
        },
        .host_types => |items| for (items) |it| try add.item(it, 0),
        .module_types => |t| try add.moduleTypes(t),
    } else if (ctx.kind == .name) {
        // The compiler never got to the cursor: the code around it does not
        // parse yet. What the file declares, and what is always there.
        try add.fallback();
    }
    out.items = list.items;
    return out;
}

/// The methods the host calls that the struct at the cursor has not
/// written yet, each offered whole: `fn input(self, event: InputEvent)`
/// and an empty body, indented as the line is, the cursor inside.
fn hooks(gpa: Allocator, arena: Allocator, source: []const u8, ctx: cursor.Context, options: service.Options, list: *std.ArrayList(Item)) service.Error!void {
    const vm = try service.newVm(gpa, options);
    defer vm.destroy();
    _ = try vm.compileSession();
    const written = try cursor.structMethods(gpa, arena, source, ctx.start);
    const from = if (ctx.kind == .method_name) ctx.decl_start else ctx.start;
    const line_start = if (std.mem.findScalarLast(u8, source[0..from], '\n')) |n| n + 1 else 0;
    var indent_end = line_start;
    while (indent_end < from and (source[indent_end] == ' ' or source[indent_end] == '\t')) indent_end += 1;
    const indent = source[line_start..indent_end];
    outer: for (vm.hooks.items) |hook| {
        for (written) |w| if (std.mem.eql(u8, w, hook.name)) continue :outer;
        var header: Writer.Allocating = .init(arena);
        header.writer.print("fn {s}(self", .{hook.name}) catch return error.OutOfMemory;
        for (hook.params) |p| {
            const t = try host.typeOf(vm, p.type);
            header.writer.print(", {s}: {s}", .{ p.name, vm.session.?.pool.name(t) }) catch return error.OutOfMemory;
        }
        header.writer.writeByte(')') catch return error.OutOfMemory;
        const head = header.written();
        const insert = try arena.print("{s} {{\n{s}    \n{s}}}", .{ head, indent, indent });
        try list.append(arena, .{
            .label = try arena.dupe(u8, hook.name),
            .kind = .method,
            .detail = head,
            .doc = if (hook.doc) |d| try arena.dupe(u8, d) else null,
            .insert = insert,
            .caret = @intCast(head.len + 3 + indent.len + 4),
        });
    }
}

/// What the compiler knows of the call the string `at` is an argument of:
/// the file is compiled with the string emptied and closed, and the call
/// closed where the line leaves it open, so that the call is reached.
fn knownCall(gpa: Allocator, arena: Allocator, name: []const u8, source: []const u8, at: cursor.StringArgument, options: service.Options) service.Error!cursor.StringArgument.Known {
    const closed = at.end < source.len and source[at.end] == '"';
    const emptied = try std.mem.concat(gpa, u8, &.{ source[0..at.start], if (closed) "" else "\"", source[at.end..] });
    defer gpa.free(emptied);
    // Past the closing quote, among the call's arguments still.
    const after = at.start + 1;
    const text = try cursor.rewriteForCall(gpa, emptied, after);
    defer gpa.free(text);
    const site = (try cursor.call(gpa, text, after)) orelse return .unknown;
    const a = try Analysis.create(gpa, name, text, options, false);
    defer a.deinit();
    const c = for (a.recorder.calls.items) |c| {
        if (c.callee_end == site.callee_end) break c;
    } else return .unknown;
    const u = a.useStarting(c.name.start) orelse return .unknown;
    switch (u.kind) {
        // One a value of the language's has: a list's, a string's.
        .builtin_method => return .other,
        .method, .function => {},
        else => return .unknown,
    }
    const ht = a.pool().hostOf(u.owner) orelse return if (u.decl != null) .other else .unknown;
    const found = host.member(a.vm, ht, a.textOf(c.name)) orelse return .unknown;
    const method = switch (found) {
        .method => |m| m,
        else => return .unknown,
    };
    const sig = try host.signature(a.vm, arena, method);
    if (site.arg >= sig.params.len) return .unknown;
    return .{ .host = .{
        .of = try arena.dupe(u8, host.nameOf(method.owner)),
        .param = try arena.dupe(u8, sig.params[site.arg].name),
    } };
}

/// What an `@import("` may name: the modules built in, and the files the
/// host says a script may import, but this one.
fn importable(gpa: Allocator, arena: Allocator, name: []const u8, at: [2]u32, options: service.Options) service.Error!Completions {
    var list: std.ArrayList(Item) = .empty;
    const vm = try service.newVm(gpa, options);
    defer vm.destroy();
    var modules = vm.native_modules.keyIterator();
    while (modules.next()) |module| try list.append(arena, .{ .label = try arena.dupe(u8, module.*), .kind = .module, .detail = "built in", .rank = 0 });
    if (options.imports) |files| for (try files.list(files.context, arena)) |path| {
        if (std.mem.eql(u8, path, name)) continue;
        try list.append(arena, .{ .label = path, .kind = .module, .detail = "a script", .rank = 1 });
    };
    return .{ .items = list.items, .start = at[0], .end = at[1] };
}

/// What the other files declare at their top, for a name being typed: each
/// put in as `file.Name`, and the file imported at the top of this one if it
/// is not yet. After what is in scope.
fn elsewhere(gpa: Allocator, arena: Allocator, name: []const u8, source: []const u8, options: service.Options, list: *std.ArrayList(Item)) service.Error!void {
    const files = options.imports orelse return;
    const loader = options.loader orelse return;
    const here = try imports.top(gpa, arena, source);
    // What this file imports, by the name the loader knows it by: the same
    // file however its import spells it.
    const known = try arena.alloc(?[]const u8, here.imports.len);
    for (here.imports, known) |i, *k| {
        const loaded = loader.load(loader.context, gpa, name, i.path) catch {
            k.* = null;
            continue;
        };
        gpa.free(loaded.source);
        k.* = try arena.dupe(u8, loaded.name);
        gpa.free(loaded.name);
    }
    for (try files.list(files.context, arena)) |path| {
        const loaded = loader.load(loader.context, gpa, name, path) catch continue;
        defer gpa.free(loaded.source);
        defer gpa.free(loaded.name);
        if (std.mem.eql(u8, loaded.name, name) or std.mem.eql(u8, path, name)) continue;
        const there = try imports.top(gpa, arena, loaded.source);
        if (there.decls.len == 0) continue;
        const imported: ?[]const u8 = for (here.imports, known) |i, k| {
            if (k) |canonical| if (std.mem.eql(u8, canonical, loaded.name)) break i.name;
        } else null;
        const alias = imported orelse try imports.aliasFor(arena, path, here);
        const also: ?Also = if (imported == null) .{
            .at = here.importPlace(source),
            .text = try arena.print("const {s} = @import(\"{s}\");\n", .{ alias, path }),
        } else null;
        for (there.decls) |d| try list.append(arena, .{
            .label = d.name,
            .kind = d.kind,
            .detail = try arena.print("{s}.{s}, from {s}", .{ alias, d.name, path }),
            .doc = if (imported == null) try arena.print("Put in as `{s}.{s}`, with `const {s} = @import(\"{s}\");` at the top.", .{ alias, d.name, alias, path }) else null,
            .rank = 3,
            .insert = try arena.print("{s}.{s}", .{ alias, d.name }),
            .also = also,
        });
    }
}

const Adder = struct {
    a: *Analysis,
    arena: Allocator,
    list: *std.ArrayList(Item),

    fn has(ad: *const Adder, label: []const u8) bool {
        for (ad.list.items) |i| if (std.mem.eql(u8, i.label, label)) return true;
        return false;
    }

    fn push(ad: *Adder, label: []const u8, kind: Kind, detail: []const u8, doc: ?[]const u8, rank: u8) Allocator.Error!void {
        if (std.mem.eql(u8, label, Recorder.placeholder) or ad.has(label)) return;
        try ad.list.append(ad.arena, .{
            .label = try ad.arena.dupe(u8, label),
            .kind = kind,
            .detail = try ad.arena.dupe(u8, detail),
            .doc = if (doc) |d| try ad.arena.dupe(u8, d) else null,
            .rank = rank,
        });
    }

    /// A name with a declaration: its text and doc from the declaration,
    /// or its type when the declaration is a local's.
    fn declared(ad: *Adder, label: []const u8, kind: Kind, t: Type, at: ?diag.Location, rank: u8) Allocator.Error!void {
        if (at) |loc| if (ad.a.declAt(loc)) |d| return ad.push(label, kind, d.detail, d.doc, rank);
        const detail = if (ad.a.pool().signatureOf(t)) |sig| blk: {
            var out: Writer.Allocating = .init(ad.arena);
            ad.a.writeSignature(&out.writer, label, sig, false) catch return error.OutOfMemory;
            break :blk out.written();
        } else ad.a.typeName(t);
        try ad.push(label, kind, detail, null, rank);
    }

    fn item(ad: *Adder, it: Recorder.Item, rank: u8) Allocator.Error!void {
        if (it.decl == null) if (ad.a.vm.host_docs.get(it.name)) |doc| return ad.push(it.name, .of(it.kind), "given by the host", doc, rank);
        if (it.kind == .builtin_function) {
            if (docs.find(&docs.prelude, it.name)) |e| return ad.push(it.name, .builtin_function, e.sig, e.doc, rank);
            return ad.push(it.name, .builtin_function, "given by the host", null, rank);
        }
        try ad.declared(it.name, .of(it.kind), it.type, it.decl, rank);
    }

    fn keywords(ad: *Adder) Allocator.Error!void {
        for (token.keywords.keys()) |k| try ad.push(k, .keyword, "", null, 3);
    }

    fn builtinEntry(ad: *Adder, kind: Kind, receiver: Type, e: docs.Entry) Allocator.Error!void {
        var out: Writer.Allocating = .init(ad.arena);
        ad.a.writeBuiltinSig(&out.writer, receiver, e.sig) catch return error.OutOfMemory;
        try ad.push(e.name, kind, out.written(), e.doc, 0);
    }

    /// What a value of type `t` has, after its `.`.
    fn members(ad: *Adder, t0: Type) Allocator.Error!void {
        const p = ad.a.pool();
        const t = p.isOptional(t0) orelse t0;
        if (p.hostOf(t)) |ht| return host.eachMember(ad.a.vm, ht, HostMembers{ .ad = ad, .of = ht }, HostMembers.add);
        if (p.structOf(t)) |s| {
            for (s.fields.items) |fd| {
                if (fd.host) {
                    try ad.push(fd.name, .field, "given by the host", fd.doc, 0);
                } else {
                    try ad.declared(fd.name, if (fd.is_signal) .signal else .field, fd.type, .{ .file = fd.file, .span = fd.span }, 0);
                }
            }
            var at: ?*types.Struct = s;
            while (at) |x| : (at = x.parent) for (x.methods.values()) |m| {
                if (m.sig.has_self) try ad.declared(m.name, .method, try p.function(m.sig), .{ .file = m.file, .span = m.span }, 0);
            };
            return;
        }
        if (p.enumOf(t)) |e| {
            for (e.methods.values()) |m| if (m.sig.has_self) try ad.declared(m.name, .method, try p.function(m.sig), .{ .file = m.file, .span = m.span }, 0);
            for (docs.enum_value) |d| if (!e.methods.contains(d.name)) try ad.builtinEntry(.builtin_method, t, d);
            return;
        }
        const props: []const []const u8 = switch (t) {
            .string => &.{"len"},
            .vec2 => &.{ "x", "y" },
            .vec3 => &.{ "x", "y", "z" },
            .color => &.{ "r", "g", "b", "a" },
            .quat => &.{ "x", "y", "z", "w" },
            .@"error" => &.{ "name", "message" },
            else => if (p.listOf(t) != null or p.mapOf(t) != null) &.{"len"} else &.{},
        };
        for (props) |n| if (docs.find(&docs.property, n)) |e| try ad.builtinEntry(.property, t, e);
        for (Analysis.methodTable(p, t)) |e| {
            if (try builtins.methodIn(p, t, e.name, &.{}) != null) try ad.builtinEntry(.builtin_method, t, e);
        }
    }

    /// What a value of one of the host's types has, after its `.`.
    const HostMembers = struct {
        ad: *Adder,
        of: *const reflect.Type,

        fn add(h: HostMembers, name: []const u8, found: host.Member) Allocator.Error!void {
            const kind: Kind = switch (found) {
                .field => .field,
                .method => .method,
                .declared => |d| if (d.type == .signal) .signal else .field,
            };
            try h.ad.push(name, kind, try host.detail(h.ad.a.vm, h.ad.arena, h.of, name, found), host.docOf(h.ad.a.vm, found), 0);
        }
    };

    /// What a struct, an enum or a module declares, after its name and `.`.
    fn statics(ad: *Adder, t: Type) Allocator.Error!void {
        const p = ad.a.pool();
        if (p.metaOf(t)) |inner| {
            if (p.structOf(inner)) |s| {
                var at: ?*types.Struct = s;
                while (at) |x| : (at = x.parent) {
                    for (x.consts.values()) |k| try ad.declared(k.name, .constant, k.type, .{ .file = x.file, .span = k.span }, 0);
                    for (x.methods.values()) |m| try ad.declared(m.name, .method, try p.function(m.sig), .{ .file = m.file, .span = m.span }, if (m.sig.has_self) 1 else 0);
                }
            } else if (p.enumOf(inner)) |e| {
                try ad.enumMembers(inner);
                for (e.methods.values()) |m| try ad.declared(m.name, .method, try p.function(m.sig), .{ .file = m.file, .span = m.span }, 1);
                for (docs.enum_type) |d| if (!e.methods.contains(d.name)) try ad.builtinEntry(.builtin_method, t, d);
            }
            return;
        }
        const m = p.moduleOf(t) orelse return;
        for (m.exports.keys(), m.exports.values()) |n, ex| {
            if (m.globals.get(n)) |g| {
                try ad.declared(n, .of(Recorder.globalKind(g.kind)), ex.type, .{ .file = m.object.file, .span = g.span }, 0);
                continue;
            }
            // A module built in, or the host's: its table says what it is.
            const is_fn = if (ex.value) |v| v.tag == .native or v.tag == .function else false;
            const kind: Kind = if (is_fn) .builtin_function else .constant;
            if (docs.find(docs.module(m.name), n)) |e| try ad.push(n, kind, e.sig, e.doc, 0) else try ad.push(n, kind, ad.a.typeName(ex.type), null, 0);
        }
    }

    fn enumMembers(ad: *Adder, t: Type) Allocator.Error!void {
        const e = ad.a.pool().enumOf(t) orelse return;
        for (e.members, 0..) |n, i| {
            const at: ?diag.Location = if (i < e.spans.len) .{ .file = e.file, .span = e.spans[i] } else null;
            try ad.declared(n, .enum_member, e.self_type, at, 0);
        }
    }

    /// The members of the enum a place wants, each with the dot it is
    /// written with there. Nothing where the place wants something else.
    fn wantedMembers(ad: *Adder, wanted: Type) Allocator.Error!void {
        const p = ad.a.pool();
        const e = p.enumOf(p.isOptional(wanted) orelse wanted) orelse return;
        for (e.members, 0..) |n, i| {
            const at: ?diag.Location = if (i < e.spans.len) .{ .file = e.file, .span = e.spans[i] } else null;
            try ad.declared(try ad.arena.print(".{s}", .{n}), .enum_member, e.self_type, at, 0);
        }
    }

    fn fields(ad: *Adder, t: Type, given: []const []const u8) Allocator.Error!void {
        const s = ad.a.pool().structOf(t) orelse return;
        for (s.fields.items) |fd| {
            if (fd.is_signal) continue;
            const set = for (given) |g| {
                if (std.mem.eql(u8, g, fd.name)) break true;
            } else false;
            if (set) continue;
            if (fd.host) {
                try ad.push(fd.name, .field, "given by the host", fd.doc, 0);
            } else {
                try ad.declared(fd.name, .field, fd.type, .{ .file = fd.file, .span = fd.span }, 0);
            }
        }
    }

    /// Whether a value of type `tested` may be one of the type `meta` names,
    /// and is not known to be one already: an arm of the host's union it is,
    /// a struct extending its own.
    fn mayBe(ad: *const Adder, tested: Type, meta: Type) bool {
        const p = ad.a.pool();
        const inner = p.metaOf(meta) orelse return false;
        const of = p.isOptional(tested) orelse tested;
        if (p.hostOf(of)) |u| {
            if (u.kind != .@"union") return false;
            const arm = p.hostOf(inner) orelse return false;
            const owner = host.unionOf(ad.a.vm, arm) orelse return false;
            return owner.same(u);
        }
        const s = p.structOf(of) orelse return false;
        const sub = p.structOf(inner) orelse return false;
        var at = sub.parent;
        while (at) |x| : (at = x.parent) if (x == s) return true;
        return false;
    }

    fn moduleTypes(ad: *Adder, t: Type) Allocator.Error!void {
        const p = ad.a.pool();
        const m = p.moduleOf(t) orelse return;
        for (m.exports.keys(), m.exports.values()) |n, ex| {
            const inner = p.metaOf(ex.type) orelse continue;
            const kind: Kind = if (p.enumOf(inner) != null) .@"enum" else .@"struct";
            const at: ?diag.Location = if (m.globals.get(n)) |g| .{ .file = m.object.file, .span = g.span } else null;
            try ad.declared(n, kind, ex.type, at, 0);
        }
    }

    fn fallback(ad: *Adder) Allocator.Error!void {
        for (ad.a.recorder.decls.items) |d| {
            if (d.at.file == ad.a.file and d.parent == null and d.kind != .@"test") try ad.push(d.name, .of(d.kind), d.detail, d.doc, 1);
        }
        for (docs.prelude) |e| try ad.push(e.name, .builtin_function, e.sig, e.doc, 2);
        try ad.keywords();
    }
};

// ---------------------------------------------------------------------------
// Signature help

pub const Signature = struct {
    /// The signature as shown: `heal(amount: int, crit: bool = false) bool`.
    label: []const u8,
    /// Where each parameter is in `label`, as byte offsets.
    params: []const [2]u32,
    /// The parameter the cursor is at.
    active: u32,
    doc: ?[]const u8 = null,
};

/// The signature of the call whose arguments `offset` is among.
pub fn signatureHelp(gpa: Allocator, arena: Allocator, name: []const u8, source: []const u8, offset: u32, options: service.Options) service.Error!?Signature {
    const site = (try cursor.call(gpa, source, offset)) orelse return null;
    const text = try cursor.rewriteForCall(gpa, source, offset);
    defer gpa.free(text);
    const a = try Analysis.create(gpa, name, text, options, true);
    defer a.deinit();
    const call = for (a.recorder.calls.items) |c| {
        if (c.callee_end == site.callee_end) break c;
    } else return null;

    var label: Writer.Allocating = .init(arena);
    var doc: ?[]const u8 = null;
    const use = a.useStarting(call.name.start);
    (blk: {
        const w = &label.writer;
        if (use) |u| if (u.kind == .method) if (u.detail) |d| {
            doc = u.doc;
            break :blk writeWithoutSelf(w, d, false);
        };
        if (use) |u| if (a.declOf(u.*)) |d| {
            doc = d.doc;
            break :blk writeWithoutSelf(w, d.detail, call.skip_self);
        };
        if (use) |u| if (a.builtin(u.*)) |e| {
            doc = e.doc;
            break :blk a.writeBuiltinSig(w, u.owner, e.sig);
        };
        const sig = call.sig orelse break :blk;
        const callee = a.textOf(call.name);
        var out: Writer.Allocating = .init(arena);
        a.writeSignature(&out.writer, callee, sig, call.skip_self) catch |e| break :blk e;
        break :blk w.writeAll(out.written()["fn ".len..]);
    }) catch return error.OutOfMemory;
    if (label.written().len == 0) return null;
    const params = try paramsOf(arena, label.written());
    const variadic = std.mem.find(u8, label.written(), "...)") != null;
    const last: u32 = @intCast(@max(params.len, 1) - 1);
    return .{
        .label = label.written(),
        .params = params,
        .active = if (variadic) @min(site.arg, last) else if (site.arg > last and params.len > 0) last + 1 else site.arg,
        .doc = if (doc) |d| try arena.dupe(u8, d) else null,
    };
}

/// A declaration's text as a call's signature: without its `fn `, and
/// without the `self` a method called on a value is given already.
fn writeWithoutSelf(w: *Writer, detail: []const u8, skip_self: bool) Writer.Error!void {
    const text = if (std.mem.startsWith(u8, detail, "fn ")) detail[3..] else detail;
    const open = std.mem.findScalar(u8, text, '(') orelse return w.writeAll(text);
    try w.writeAll(text[0 .. open + 1]);
    var rest = text[open + 1 ..];
    if (skip_self and std.mem.startsWith(u8, rest, "self")) {
        rest = rest["self".len..];
        if (std.mem.startsWith(u8, rest, ", ")) rest = rest[2..];
    }
    try w.writeAll(rest);
}

/// Where each parameter is in a signature: between its parentheses, split
/// at the commas not inside brackets or strings.
fn paramsOf(arena: Allocator, label: []const u8) Allocator.Error![]const [2]u32 {
    var list: std.ArrayList([2]u32) = .empty;
    const open = std.mem.findScalar(u8, label, '(') orelse return list.items;
    var depth: usize = 0;
    var start = open + 1;
    var i = start;
    while (i < label.len) : (i += 1) {
        switch (label[i]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) {
                    try addParam(arena, &list, label, start, i);
                    break;
                }
                depth -= 1;
            },
            '"' => {
                i += 1;
                while (i < label.len and label[i] != '"') : (i += 1) {}
            },
            ',' => if (depth == 0) {
                try addParam(arena, &list, label, start, i);
                start = i + 1;
            },
            else => {},
        }
    }
    return list.items;
}

fn addParam(arena: Allocator, list: *std.ArrayList([2]u32), label: []const u8, from: usize, to: usize) Allocator.Error!void {
    var s = from;
    var e = to;
    while (s < e and label[s] == ' ') s += 1;
    while (e > s and label[e - 1] == ' ') e -= 1;
    if (e > s) try list.append(arena, .{ @intCast(s), @intCast(e) });
}

test "a signature's parameters are found in its text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const label = "pad_start(width: int, fill: string = \", \") string";
    const params = try paramsOf(arena.allocator(), label);
    try std.testing.expectEqual(@as(usize, 2), params.len);
    try std.testing.expectEqualStrings("width: int", label[params[0][0]..params[0][1]]);
    try std.testing.expectEqualStrings("fill: string = \", \"", label[params[1][0]..params[1][1]]);
    try std.testing.expectEqual(@as(usize, 0), (try paramsOf(arena.allocator(), "pop() ?T")).len);
}
