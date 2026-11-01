// SPDX-License-Identifier: BSD-2-Clause

//! Flux - a scripting language for games and applications, with Zig's and
//! C's syntax, signals and coroutines built in, and Python's reach.

pub const diag = @import("diag.zig");

pub const syntax = struct {
    pub const token = @import("syntax/token.zig");
    pub const lex = @import("syntax/lex.zig");
    pub const ast = @import("syntax/ast.zig");
    pub const parse = @import("syntax/parse.zig");
    pub const dump = @import("syntax/dump.zig");
};

pub const Vm = @import("vm/Vm.zig");
pub const Value = @import("vm/value.zig").Value;
pub const object = @import("vm/object.zig");
pub const Compiler = @import("compile/Compiler.zig");
pub const image = @import("image.zig");

pub const run = @import("vm/call.zig").runModule;
pub const call = @import("vm/call.zig").call;
pub const update = @import("vm/call.zig").update;
pub const renderPanic = @import("vm/panic.zig").render;
pub const gc = @import("vm/gc.zig");
pub const disasm = @import("disasm.zig");
pub const os = @import("lib/os.zig");
pub const color_names = @import("lib/color_names.zig");
pub const bind = @import("bind.zig");
pub const FileLoader = @import("api.zig").FileLoader;

/// A script's structs, from the host: `vm.instantiate`, `vm.callMethod` and
/// `vm.connectSignal` and the rest on `Vm`, and these, which need none.
pub const Member = @import("api.zig").Member;
pub const HostValue = @import("api.zig").HostValue;
pub const Resolver = object.Resolver;
/// One of the host's types as a script sees it. See `Vm.HostType`.
pub const HostType = Vm.HostType;
/// A method of another type's, named as a value's own: see `Vm.extend`.
pub const Alias = @import("reflect.zig").Alias;
/// Said of a type whose methods' errors a script catches: see
/// `reflect.zig`.
pub const GivesErrors = @import("reflect.zig").GivesErrors;
/// What a method that gives back a `flux.Value` gives: see `reflect.zig`.
pub const Returns = @import("reflect.zig").Returns;
pub const Takes = @import("reflect.zig").Takes;
/// What awaiting the task a method gives gives: see `reflect.zig`.
pub const Pending = @import("reflect.zig").Pending;
pub const Hook = Vm.Hook;
pub const Annotation = Vm.Annotation;
pub const Doc = Vm.Doc;
pub const DeclaredMember = Vm.DeclaredMember;
pub const classOf = @import("api.zig").classOf;
pub const methodsOf = @import("api.zig").methodsOf;
pub const signalsOf = @import("api.zig").signalsOf;
/// A struct's fields, `@export`s among them, as an editor shows them and a
/// host sets them: `fieldsOf`, `annotationOf`, and `vm.setField`.
pub const FieldInfo = @import("api.zig").FieldInfo;
pub const FieldKind = @import("api.zig").FieldKind;
pub const Shape = @import("api.zig").Shape;
pub const Within = @import("api.zig").Within;
pub const within = @import("api.zig").within;
pub const fieldsOf = @import("api.zig").fieldsOf;
pub const annotationOf = @import("api.zig").annotationOf;
pub const enumMember = @import("api.zig").enumMember;

/// What an editor asks about code being written: highlighting, hovers,
/// completions, where names are declared. `flux lsp` serves it to editors.
pub const service = @import("service.zig");
pub const lsp = @import("lsp.zig");

/// The C API of `include/fluxion_script.h`. Its functions are exported, so
/// a program with C beside it writes `comptime { _ = flux.c; }`.
pub const c = @import("c.zig");

test {
    _ = diag;
    _ = syntax.token;
    _ = syntax.lex;
    _ = @import("syntax/strings.zig");
    _ = @import("syntax/lex_test.zig");
    _ = @import("syntax/parse_test.zig");
    _ = @import("vm/value.zig");
    _ = @import("vm/table.zig");
    _ = @import("vm/code.zig");
    _ = @import("vm/heap.zig");
    _ = @import("vm/strings.zig");
    _ = @import("vm/format.zig");
    _ = @import("lib/quat.zig");
    _ = @import("compile/scan.zig");
    _ = @import("run_test.zig");
    _ = @import("reload_test.zig");
    _ = @import("host_test.zig");
    _ = @import("bind.zig");
    _ = os;
    _ = @import("reflect_test.zig");
    _ = @import("host_compile_test.zig");
    _ = @import("host_task_test.zig");
    _ = @import("image_test.zig");
    _ = service;
    _ = @import("service/complete.zig");
    _ = lsp;
}
