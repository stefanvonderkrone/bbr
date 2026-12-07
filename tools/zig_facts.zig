const std = @import("std");
const Ast = std.zig.Ast;
const Index = Ast.Node.Index;
const Span = struct { start: usize, end: usize, line: usize, end_line: usize };
const Token = struct { tag: []const u8, span: Span };
const Group = struct { start: usize, end: usize };
const Param = struct { name: ?[]const u8, span: Span, type: Span, text: []const u8 };
const Function = struct {
    name: ?[]const u8,
    proto: Span,
    parameters: Span,
    params: []const Param,
    returns: ?Span,
    return_text: ?[]const u8,
    body: ?Span,

    pub fn jsonStringify(value: Function, s: *std.json.Stringify) !void {
        try s.beginObject();
        inline for (@typeInfo(Function).@"struct".fields) |field| {
            try s.objectField(field.name);
            try s.write(@field(value, field.name));
        }
        try s.endObject();
    }
};
const Argument = struct { node: Index, span: Span, text: []const u8 };
const Call = struct { callee: []const u8, chain: []const []const u8, args: []const Index, arguments: []const Argument };
const Variable = struct { name: []const u8, constant: bool, init: ?Index, init_text: ?[]const u8 };
const Field = struct { name: []const u8, type: ?Index, type_text: ?[]const u8, callback: bool };
const Switch = struct { operand: Index, prongs: []const Index, body: Span };
const Prong = struct { items: []const Index, body: Index, payload: ?[]const u8 };
const Conditional = struct { condition: Index, then: Index, otherwise: ?Index };
const Node = struct {
    id: Index,
    tag: []const u8,
    span: Span,
    text: ?[]const u8 = null,
    function: ?Function = null,
    call: ?Call = null,
    builtin: ?[]const u8 = null,
    args: ?[]const Index = null,
    arguments: ?[]const Argument = null,
    variable: ?Variable = null,
    field: ?Field = null,
    container: ?[]const u8 = null,
    test_name: ?[]const u8 = null,
    name_kind: ?[]const u8 = null,
    lhs: ?Index = null,
    rhs: ?Index = null,
    payload: ?[]const u8 = null,
    switch_expr: ?Switch = null,
    prong: ?Prong = null,
    conditional: ?Conditional = null,
    owner_fn: ?[]const u8 = null,
    owner_container: ?[]const u8 = null,
    container_level: ?bool = null,
    block: ?Span = null,
    in_test: bool = false,
};

const Facts = struct {
    path: []const u8,
    source: []const u8,
    parse_errors: usize,
    nodes: []Node,
    tokens: []const Token,
    groups: []const Group,
};

const Parser = struct {
    a: std.mem.Allocator,
    tree: Ast,
    lines: []usize,

    fn span(p: Parser, start: usize, end: usize) Span {
        return .{ .start = start, .end = end, .line = p.line(start), .end_line = p.line(end) };
    }

    fn line(p: Parser, offset: usize) usize {
        var low: usize = 0;
        var high = p.lines.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (p.lines[mid] <= offset) low = mid + 1 else high = mid;
        }
        return low;
    }

    fn tokenSpan(p: Parser, token: Ast.TokenIndex) Span {
        const start = p.tree.tokenStart(token);
        return p.span(start, start + p.tree.tokenSlice(token).len);
    }

    fn nodeSpan(p: Parser, node: Index) Span {
        return p.span(p.tree.tokenStart(p.tree.firstToken(node)), p.tokenSpan(p.tree.lastToken(node)).end);
    }

    fn text(p: Parser, node: Index) []const u8 {
        const s = p.nodeSpan(node);
        return p.tree.source[s.start..s.end];
    }

    fn tokenText(p: Parser, token: ?Ast.TokenIndex) ?[]const u8 {
        return if (token) |t| p.tree.tokenSlice(t) else null;
    }

    fn chain(p: Parser, node: Index, result: *std.ArrayList([]const u8)) !void {
        switch (p.tree.nodeTag(node)) {
            .field_access => {
                const data = p.tree.nodeData(node).node_and_token;
                try p.chain(data[0], result);
                try result.append(p.a, p.tree.tokenSlice(data[1]));
            },
            .identifier, .enum_literal => try result.append(p.a, p.tree.tokenSlice(p.tree.nodeMainToken(node))),
            else => try result.append(p.a, p.text(node)),
        }
    }

    fn callback(p: Parser, node: Index) bool {
        var buffer: [1]Index = undefined;
        if (p.tree.fullFnProto(&buffer, node) != null) return true;
        if (p.tree.fullPtrType(node)) |ptr| return p.callback(ptr.ast.child_type);
        if (p.tree.nodeTag(node) == .optional_type) return p.callback(p.tree.nodeData(node).node);
        return false;
    }

    fn arguments(p: Parser, args: []const Index) ![]const Argument {
        const result = try p.a.alloc(Argument, args.len);
        for (result, args) |*arg, node| arg.* = .{ .node = node, .span = p.nodeSpan(node), .text = p.text(node) };
        return result;
    }

    fn collect(p: Parser, path: []const u8) !Facts {
        const tree = &p.tree;
        var nodes: std.ArrayList(Node) = .empty;
        const definition_protos = try p.a.alloc(bool, tree.nodes.len);
        @memset(definition_protos, false);
        for (1..tree.nodes.len) |i| {
            const node: Index = @enumFromInt(i);
            if (tree.nodeTag(node) == .fn_decl)
                definition_protos[@intFromEnum(tree.nodeData(node).node_and_node[0])] = true;
        }
        for (1..tree.nodes.len) |i| {
            const id: Index = @enumFromInt(i);
            const tag = tree.nodeTag(id);
            const data = tree.nodeData(id);
            const main_token = tree.nodeMainToken(id);
            var n: Node = .{ .id = id, .tag = @tagName(tag), .span = p.nodeSpan(id) };
            const structural = std.mem.startsWith(u8, n.tag, "block") or
                std.mem.startsWith(u8, n.tag, "container_decl") or tag == .fn_decl;
            if (!structural) n.text = p.text(id);
            var fn_buffer: [1]Index = undefined;
            if (tree.fullFnProto(&fn_buffer, id)) |proto| {
                if (!definition_protos[i]) {
                    var params: std.ArrayList(Param) = .empty;
                    var it = proto.iterate(tree);
                    var close = proto.lparen + 1;
                    while (it.next()) |param| {
                        const t = if (param.type_expr) |expr| p.nodeSpan(expr) else p.tokenSpan(param.anytype_ellipsis3.?);
                        const first = param.comptime_noalias orelse param.name_token;
                        const s = p.span(if (first) |f| tree.tokenStart(f) else t.start, t.end);
                        try params.append(p.a, .{ .name = p.tokenText(param.name_token), .span = s, .type = t, .text = tree.source[t.start..t.end] });
                        close = (if (param.type_expr) |expr| tree.lastToken(expr) else param.anytype_ellipsis3.?) + 1;
                    }
                    if (tree.tokenTag(close) == .comma) close += 1;
                    const ret = proto.ast.return_type.unwrap();
                    var return_span: ?Span = if (ret) |r| p.nodeSpan(r) else null;
                    if (ret) |r| {
                        const token = tree.firstToken(r);
                        if (token > 0 and tree.tokenTag(token - 1) == .bang)
                            return_span.?.start = tree.tokenStart(token - 1);
                    }
                    const proto_span = p.nodeSpan(proto.ast.proto_node);
                    n.function = .{
                        .name = p.tokenText(proto.name_token),
                        .proto = proto_span,
                        .parameters = p.span(p.tokenSpan(proto.lparen).end, tree.tokenStart(close)),
                        .params = try params.toOwnedSlice(p.a),
                        .returns = return_span,
                        .return_text = if (return_span) |s| tree.source[s.start..s.end] else null,
                        .body = if (tag == .fn_decl) p.nodeSpan(data.node_and_node[1]) else null,
                    };
                }
            }
            if (tag == .test_decl) {
                const name = data.opt_token_and_node[0].unwrap();
                n.test_name = p.tokenText(name);
                n.name_kind = if (name) |t| @tagName(tree.tokenTag(t)) else "none";
                n.rhs = data.opt_token_and_node[1];
            }
            if (tree.fullVarDecl(id)) |decl| {
                const init = decl.ast.init_node.unwrap();
                n.variable = .{
                    .name = tree.tokenSlice(decl.ast.mut_token + 1),
                    .constant = tree.tokenTag(decl.ast.mut_token) == .keyword_const,
                    .init = init,
                    .init_text = if (init) |expr| p.text(expr) else null,
                };
            }
            if (tree.fullContainerField(id)) |field| {
                const ty = field.ast.type_expr.unwrap();
                n.field = .{
                    .name = tree.tokenSlice(field.ast.main_token),
                    .type = ty,
                    .type_text = if (ty) |t| p.text(t) else null,
                    .callback = if (ty) |t| p.callback(t) else false,
                };
            }
            var container_buffer: [2]Index = undefined;
            if (tree.fullContainerDecl(&container_buffer, id)) |_| n.container = "an anonymous container";
            var call_buffer: [1]Index = undefined;
            if (tree.fullCall(&call_buffer, id)) |call| {
                var parts: std.ArrayList([]const u8) = .empty;
                try p.chain(call.ast.fn_expr, &parts);
                n.call = .{ .callee = p.text(call.ast.fn_expr), .chain = try parts.toOwnedSlice(p.a), .args = try p.a.dupe(Index, call.ast.params), .arguments = try p.arguments(call.ast.params) };
            }
            switch (tag) {
                .builtin_call_two, .builtin_call_two_comma => {
                    n.builtin = tree.tokenSlice(main_token);
                    var args: std.ArrayList(Index) = .empty;
                    const pair = data.opt_node_and_opt_node;
                    if (pair[0].unwrap()) |arg| try args.append(p.a, arg);
                    if (pair[1].unwrap()) |arg| try args.append(p.a, arg);
                    n.args = try args.toOwnedSlice(p.a);
                },
                .builtin_call, .builtin_call_comma => {
                    n.builtin = tree.tokenSlice(main_token);
                    n.args = try p.a.dupe(Index, tree.extraDataSlice(data.extra_range, Index));
                },
                .@"catch",
                .add,
                .sub,
                .mul,
                .div,
                .mod,
                .equal_equal,
                .bang_equal,
                .less_than,
                .greater_than,
                .less_or_equal,
                .greater_or_equal,
                .bit_or,
                .bit_and,
                .bit_xor,
                .shl,
                .shr,
                .bool_and,
                .bool_or,
                .@"orelse",
                .assign,
                => {
                    n.lhs = data.node_and_node[0];
                    n.rhs = data.node_and_node[1];
                    if (tag == .@"catch" and tree.tokenTag(main_token + 1) == .pipe)
                        n.payload = tree.tokenSlice(main_token + 2);
                },
                .grouped_expression => n.lhs = data.node_and_token[0],
                else => {},
            }
            if (n.args) |args| n.arguments = try p.arguments(args);
            if (tree.fullSwitch(id)) |sw| n.switch_expr = .{
                .operand = sw.ast.condition,
                .prongs = sw.ast.cases,
                .body = p.span(tree.tokenStart(tree.lastToken(sw.ast.condition) + 2), p.tokenSpan(tree.lastToken(id)).end),
            };
            if (tree.fullSwitchCase(id)) |prong| n.prong = .{ .items = prong.ast.values, .body = prong.ast.target_expr, .payload = p.tokenText(prong.payload_token) };
            if (tree.fullIf(id)) |cond| n.conditional = .{ .condition = cond.ast.cond_expr, .then = cond.ast.then_expr, .otherwise = cond.ast.else_expr.unwrap() };
            if (n.function != null or n.variable != null or n.field != null or n.container != null or
                n.name_kind != null or n.prong != null or n.switch_expr != null or tag == .@"catch")
                n.text = null;
            try nodes.append(p.a, n);
        }
        // Declarations name their container expression, not its nested containers.
        for (nodes.items) |n| if (n.variable) |v| {
            if (v.init) |expr| {
                const target = &nodes.items[@intFromEnum(expr) - 1];
                if (target.container != null) target.container = v.name;
            }
        };
        const keep = try p.a.alloc(bool, nodes.items.len);
        for (nodes.items, keep) |n, *selected| selected.* = n.function != null or n.name_kind != null or
            n.variable != null or n.field != null or n.call != null or n.builtin != null or
            n.container != null or n.switch_expr != null or n.prong != null or n.conditional != null or
            std.mem.eql(u8, n.tag, "catch") or std.mem.eql(u8, n.tag, "assign");
        var changed = true;
        while (changed) {
            changed = false;
            for (nodes.items, keep) |n, selected| {
                if (!selected) continue;
                var refs: std.ArrayList(Index) = .empty;
                if (n.lhs) |r| try refs.append(p.a, r);
                if (n.rhs) |r| try refs.append(p.a, r);
                if (n.call) |c| try refs.appendSlice(p.a, c.args);
                if (n.args) |args| try refs.appendSlice(p.a, args);
                if (n.variable) |v| if (v.init) |r| {
                    try refs.append(p.a, r);
                };
                if (n.field) |f| if (f.type) |r| {
                    try refs.append(p.a, r);
                };
                if (n.switch_expr) |sw| try refs.append(p.a, sw.operand);
                if (n.prong) |pr| {
                    try refs.appendSlice(p.a, pr.items);
                    try refs.append(p.a, pr.body);
                }
                if (n.conditional) |c| {
                    try refs.appendSlice(p.a, &.{ c.condition, c.then });
                    if (c.otherwise) |r| try refs.append(p.a, r);
                }
                for (refs.items) |r| {
                    const i = @intFromEnum(r) - 1;
                    if (!keep[i]) {
                        keep[i] = true;
                        changed = true;
                    }
                }
            }
        }
        var scopes: std.ArrayList(usize) = .empty;
        for (nodes.items, 0..) |n, i| {
            if (n.container != null or n.function != null or n.name_kind != null or std.mem.startsWith(u8, n.tag, "block"))
                try scopes.append(p.a, i);
        }
        for (nodes.items, keep) |*n, selected| {
            if (!selected) continue;
            var block_size: usize = std.math.maxInt(usize);
            var fn_size: usize = std.math.maxInt(usize);
            var container_size: usize = std.math.maxInt(usize);
            for (scopes.items) |i| {
                const scope = nodes.items[i];
                if (scope.id == n.id or scope.span.start > n.span.start or scope.span.end < n.span.end) continue;
                const size = scope.span.end - scope.span.start;
                if (scope.name_kind != null) n.in_test = true;
                if (scope.function) |f| {
                    if (f.body != null and size < fn_size) {
                        n.owner_fn = f.name;
                        fn_size = size;
                    }
                }
                if (scope.container) |name| {
                    if (size < container_size) {
                        n.owner_container = name;
                        container_size = size;
                    }
                }
                if (std.mem.startsWith(u8, scope.tag, "block") and size < block_size) {
                    n.block = scope.span;
                    block_size = size;
                }
            }
            if (n.variable != null) n.container_level = container_size < block_size or n.block == null;
        }
        var tokens: std.ArrayList(Token) = .empty;
        var groups: std.ArrayList(Group) = .empty;
        var stack: std.ArrayList(usize) = .empty;
        var tokenizer = std.zig.Tokenizer.init(tree.source);
        var previous: usize = 0;
        while (true) {
            const t = tokenizer.next();
            // The tokenizer skips ordinary comments. Only its skipped gaps can contain them.
            var gap = previous;
            while (std.mem.indexOf(u8, tree.source[gap..t.loc.start], "//")) |offset| {
                const start = gap + offset;
                const end = if (std.mem.indexOfScalar(u8, tree.source[start..t.loc.start], '\n')) |nl| start + nl else t.loc.start;
                try tokens.append(p.a, .{ .tag = "line_comment", .span = p.span(start, end) });
                gap = end;
            }
            switch (t.tag) {
                .string_literal, .char_literal, .multiline_string_literal_line, .doc_comment, .container_doc_comment => try tokens.append(p.a, .{ .tag = @tagName(t.tag), .span = p.span(t.loc.start, t.loc.end) }),
                else => {},
            }
            switch (t.tag) {
                .l_paren, .l_brace, .l_bracket => try stack.append(p.a, t.loc.start),
                .r_paren, .r_brace, .r_bracket => if (stack.pop()) |start| {
                    try groups.append(p.a, .{ .start = start, .end = t.loc.end });
                },
                else => {},
            }
            previous = t.loc.end;
            if (t.tag == .eof) break;
        }
        var selected_nodes: std.ArrayList(Node) = .empty;
        for (nodes.items, keep) |n, selected| {
            if (selected) try selected_nodes.append(p.a, n);
        }
        return .{ .path = path, .source = tree.source, .parse_errors = tree.errors.len, .nodes = try selected_nodes.toOwnedSlice(p.a), .tokens = try tokens.toOwnedSlice(p.a), .groups = try groups.toOwnedSlice(p.a) };
    }
};

fn emit(a: std.mem.Allocator, writer: *std.Io.Writer, path: []const u8, bytes: []const u8) !void {
    const source = try a.dupeZ(u8, bytes);
    var lines: std.ArrayList(usize) = .empty;
    try lines.append(a, 0);
    for (source, 0..) |c, i| if (c == '\n') {
        try lines.append(a, i + 1);
    };
    const mode: Ast.Mode = if (std.mem.endsWith(u8, path, ".zon")) .zon else .zig;
    const p: Parser = .{ .a = a, .tree = try Ast.parse(a, source, mode), .lines = lines.items };
    const facts = try p.collect(path);
    try std.json.Stringify.value(facts, .{ .emit_null_optional_fields = false }, writer);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var buffer: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const writer = &stdout.interface;
    try writer.writeByte('[');
    var first = true;
    for (args[1..]) |path| {
        if (std.mem.eql(u8, path, "-")) {
            if (!first) try writer.writeByte(',');
            first = false;
            var input_buffer: [4096]u8 = undefined;
            var input = std.Io.File.stdin().reader(io, &input_buffer);
            try emit(a, writer, "-", try input.interface.allocRemaining(a, .unlimited));
        } else if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon")) {
            if (!first) try writer.writeByte(',');
            first = false;
            try emit(a, writer, path, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited));
        } else {
            var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(a);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
                if (!first) try writer.writeByte(',');
                first = false;
                const name = try std.fs.path.join(a, &.{ path, entry.path });
                // Release each file's AST and JSON storage before the next file.
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                try emit(arena.allocator(), writer, name, try entry.dir.readFileAlloc(io, entry.basename, arena.allocator(), .unlimited));
            }
        }
    }
    try writer.writeAll("]\n");
    try writer.flush();
}
