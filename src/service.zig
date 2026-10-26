// SPDX-License-Identifier: BSD-2-Clause

//! The language service: what an editor asks about a file being written -
//! how to colour it, what a name is and where it is declared, what could be
//! typed at the cursor, which argument of which call the cursor is in -
//! answered by compiling the file with a `compile/Recorder.zig` listening,
//! in a VM of its own that runs nothing.
//!
//! An editor in the same program calls it directly, as the IDE in
//! `fluxion-examples` does.
//! Other editors ask `flux lsp`, which answers the Language Server Protocol
//! with these.

const std = @import("std");
const fx_meta = @import("fx_meta.zig");
const Allocator = std.mem.Allocator;

const Vm = @import("vm/Vm.zig");
const Recorder = @import("compile/Recorder.zig");

pub const Analysis = @import("service/Analysis.zig");
pub const Hover = Analysis.Hover;
pub const Symbol = Analysis.Symbol;
pub const highlight = @import("service/highlight.zig");
pub const Token = highlight.Token;
pub const TokenType = highlight.TokenType;
pub const Modifiers = highlight.Modifiers;
const complete_mod = @import("service/complete.zig");
pub const complete = complete_mod.complete;
pub const signatureHelp = complete_mod.signatureHelp;
pub const Item = complete_mod.Item;
pub const Completions = complete_mod.Completions;
pub const Signature = complete_mod.Signature;
pub const cursor = @import("service/cursor.zig");
pub const docs = @import("service/docs.zig");
const catalog_mod = @import("service/catalog.zig");
/// Everything a script can call or read, as data: see `service/catalog.zig`.
pub const Catalog = catalog_mod.Catalog;
pub const catalog = catalog_mod.catalog;
pub const CatalogMember = catalog_mod.Member;
pub const CatalogType = catalog_mod.Type;
pub const CatalogParam = catalog_mod.Param;
pub const CatalogGlobal = catalog_mod.Global;
pub const CatalogHook = catalog_mod.Hook;
pub const CatalogModule = catalog_mod.Module;
pub const CatalogAnnotation = catalog_mod.Annotation;

pub const Error = error{ OutOfMemory, SetupFailed };

pub const Options = struct {
    /// Gives each VM the service makes what the host gives its scripts:
    /// natives, modules, `os`. Without it, what they use of those is
    /// reported as missing.
    setup: ?Setup = null,
    /// What may go inside the quotes of a string a call of the host's takes
    /// - the names of its own things - offered as completions there. Without
    /// it, a string offers nothing.
    strings: ?Strings = null,
    /// Where imports come from. An editor gives the text of the files it
    /// has open, and the rest from disk.
    loader: ?Vm.Loader = null,
    /// The files a script may import, offered inside `@import("`; and
    /// where a name is typed, what each declares, put in with its import.
    /// Without it, `@import("` offers the modules built in.
    imports: ?Imports = null,
    io: ?std.Io = null,
};

pub const Imports = struct {
    context: ?*anyopaque = null,
    /// Each file's path as an import names it - `res://lib/save.flux` -
    /// made in `arena`. Read through `Options.loader`.
    list: *const fn (context: ?*anyopaque, arena: Allocator) Allocator.Error![]const []const u8,
};

pub const Setup = struct {
    context: ?*anyopaque = null,
    run: *const fn (context: ?*anyopaque, vm: *Vm) anyerror!void,
};

/// A string a call takes, being typed. See `Options.strings`.
pub const StringArgument = @import("service/cursor.zig").StringArgument;

pub const Strings = struct {
    context: ?*anyopaque = null,
    /// What the string at `at` may say, made in `arena`; none for a call the
    /// host has nothing to offer for.
    values: *const fn (context: ?*anyopaque, arena: Allocator, at: StringArgument) Allocator.Error![]const StringValue,
};

/// One thing a string may say: the text, and what it is.
pub const StringValue = struct {
    label: []const u8,
    detail: []const u8 = "",
    doc: ?[]const u8 = null,
};

/// What a name is, as an editor shows it: a completion's icon, a symbol's.
pub const Kind = enum {
    variable,
    constant,
    parameter,
    function,
    method,
    field,
    signal,
    @"struct",
    @"enum",
    enum_member,
    module,
    builtin_function,
    builtin_type,
    builtin_method,
    property,
    @"test",
    keyword,
    annotation,

    pub fn of(k: Recorder.Kind) Kind {
        return @fromBackingInt(@backingInt(k));
    }
};

comptime {
    // `Kind.of` counts on the recorder's kinds coming first, in its order.
    for (fx_meta.enumFields(@typeInfo(Recorder.Kind).@"enum")) |f| {
        if (@backingInt(@field(Kind, f.name)) != f.value) @compileError("service.Kind must start with Recorder.Kind: " ++ f.name);
    }
}

/// A VM to compile in, with what the host gives its scripts.
pub fn newVm(gpa: Allocator, options: Options) Error!*Vm {
    const vm = try Vm.create(gpa, .{ .loader = options.loader, .io = options.io });
    errdefer vm.destroy();
    if (options.setup) |s| s.run(s.context, vm) catch return error.SetupFailed;
    return vm;
}

test {
    _ = cursor;
    _ = docs;
    _ = @import("service/imports.zig");
    _ = @import("service_test.zig");
}
