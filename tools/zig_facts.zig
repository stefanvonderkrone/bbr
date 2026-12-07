const std = @import("std");
const Ast = std.zig.Ast;
const Index = Ast.Node.Index;
const Span = struct { start: usize, end: usize, line: usize, end_line: usize };
const Token = struct { tag: []const u8, span: Span };
const Group = struct { start: usize, end: usize };
const Param = struct { name: ?[]const u8, span: Span, type: Span };
const Function = struct {
    name: ?[]const u8,
    proto: Span,
    parameters: Span,
    params: []const Param,
    returns: ?Span,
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
const Argument = struct { node: Index, span: Span };
const Call = struct { callee: Span, chain: []const []const u8, members: []const Span, accesses: []const Span, args: []const Index, arguments: []const Argument };
const Variable = struct { name: []const u8, constant: bool, init: ?Index };
const Field = struct { name: []const u8, type: ?Index, callback: bool };
const Switch = struct { operand: Index, prongs: []const Index, body: Span };
const Prong = struct { items: []const Index, body: Index, payload: ?[]const u8 };
const Conditional = struct { condition: Index, then: Index, otherwise: ?Index };
const Node = struct {
    id: Index,
    tag: []const u8,
    span: Span,
    function: ?Function = null,
    call: ?Call = null,
    builtin: ?[]const u8 = null,
    args: ?[]const Index = null,
    arguments: ?[]const Argument = null,
    variable: ?Variable = null,
    field: ?Field = null,
    container: ?[]const u8 = null,
    boundary_owner: bool = false,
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
    parse_error_line: ?usize = null,
    nodes: []Node,
    tokens: []const Token,
    groups: []const Group,
};

const Parser = struct {
    a: std.mem.Allocator,
    tree: Ast,
    lines: []usize,
    spans: []?Span,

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
        const index = @intFromEnum(node);
        if (p.spans[index]) |s| return s;
        const s = switch (p.tree.nodeTag(node)) {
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
            => blk: {
                const pair = p.tree.nodeData(node).node_and_node;
                break :blk p.span(p.nodeSpan(pair[0]).start, p.nodeSpan(pair[1]).end);
            },
            .field_access => blk: {
                const pair = p.tree.nodeData(node).node_and_token;
                break :blk p.span(p.nodeSpan(pair[0]).start, p.tokenSpan(pair[1]).end);
            },
            else => p.span(p.tree.tokenStart(p.tree.firstToken(node)), p.tokenSpan(p.tree.lastToken(node)).end),
        };
        p.spans[index] = s;
        return s;
    }

    fn tokenText(p: Parser, token: ?Ast.TokenIndex) ?[]const u8 {
        return if (token) |t| p.tree.tokenSlice(t) else null;
    }

    fn chain(p: Parser, node: Index, result: *std.ArrayList([]const u8), members: *std.ArrayList(Span), accesses: *std.ArrayList(Span)) !void {
        switch (p.tree.nodeTag(node)) {
            .field_access => {
                const data = p.tree.nodeData(node).node_and_token;
                try p.chain(data[0], result, members, accesses);
                try result.append(p.a, p.tree.tokenSlice(data[1]));
                try members.append(p.a, p.tokenSpan(data[1]));
                try accesses.append(p.a, p.span(p.tree.tokenStart(p.tree.nodeMainToken(node)), p.tokenSpan(data[1]).end));
            },
            else => {
                const s = p.nodeSpan(node);
                const named = p.tree.nodeTag(node) == .identifier or p.tree.nodeTag(node) == .enum_literal;
                try result.append(p.a, if (named) p.tree.tokenSlice(p.tree.nodeMainToken(node)) else "<expression>");
                try members.append(p.a, if (named) p.tokenSpan(p.tree.nodeMainToken(node)) else s);
                try accesses.append(p.a, s);
            },
        }
    }

    fn callback(p: Parser, node: Index) bool {
        if (p.tree.nodeTag(node) == .grouped_expression) return p.callback(p.tree.nodeData(node).node_and_token[0]);
        var buffer: [1]Index = undefined;
        if (p.tree.fullFnProto(&buffer, node) != null) return true;
        if (p.tree.fullPtrType(node)) |ptr| return p.callback(ptr.ast.child_type);
        if (p.tree.nodeTag(node) == .optional_type) return p.callback(p.tree.nodeData(node).node);
        return false;
    }

    fn arguments(p: Parser, args: []const Index) ![]const Argument {
        const result = try p.a.alloc(Argument, args.len);
        for (result, args) |*arg, node| arg.* = .{ .node = node, .span = p.nodeSpan(node) };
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
                        try params.append(p.a, .{ .name = p.tokenText(param.name_token), .span = s, .type = t });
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
                };
            }
            if (tree.fullContainerField(id)) |field| {
                const ty = field.ast.type_expr.unwrap();
                n.field = .{
                    .name = tree.tokenSlice(field.ast.main_token),
                    .type = ty,
                    .callback = if (ty) |t| p.callback(t) else false,
                };
            }
            var container_buffer: [2]Index = undefined;
            if (tree.fullContainerDecl(&container_buffer, id)) |container| {
                n.container = "an anonymous container";
                n.boundary_owner = container.layout_token == null and container.ast.arg == .none and
                    (tree.tokenTag(container.ast.main_token) == .keyword_struct or
                        (tree.tokenTag(container.ast.main_token) == .keyword_union and container.ast.enum_token != null));
            }
            var call_buffer: [1]Index = undefined;
            if (tree.fullCall(&call_buffer, id)) |call| {
                var parts: std.ArrayList([]const u8) = .empty;
                var members: std.ArrayList(Span) = .empty;
                var accesses: std.ArrayList(Span) = .empty;
                try p.chain(call.ast.fn_expr, &parts, &members, &accesses);
                n.call = .{
                    .callee = p.nodeSpan(call.ast.fn_expr),
                    .chain = try parts.toOwnedSlice(p.a),
                    .members = try members.toOwnedSlice(p.a),
                    .accesses = try accesses.toOwnedSlice(p.a),
                    .args = try p.a.dupe(Index, call.ast.params),
                    .arguments = try p.arguments(call.ast.params),
                };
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
            try nodes.append(p.a, n);
        }
        // Declarations name their container expression, not its nested containers.
        for (nodes.items) |n| if (n.variable) |v| {
            if (v.init) |expr| {
                const target = &nodes.items[@intFromEnum(expr) - 1];
                if (target.container != null) {
                    target.container = v.name;
                    target.boundary_owner = target.boundary_owner and v.constant and tree.fullVarDecl(n.id).?.ast.type_node == .none;
                }
            }
        };
        const keep = try p.a.alloc(bool, nodes.items.len);
        @memset(keep, false);
        var pending: std.ArrayList(Index) = .empty;
        for (nodes.items) |n| {
            if (n.function != null or n.name_kind != null or n.variable != null or n.field != null or
                n.call != null or n.builtin != null or n.container != null or n.switch_expr != null or
                n.prong != null or n.conditional != null or std.mem.eql(u8, n.tag, "catch") or std.mem.eql(u8, n.tag, "assign"))
                try retain(p.a, keep, &pending, n.id);
        }
        while (pending.pop()) |id| {
            const n = nodes.items[@intFromEnum(id) - 1];
            if (n.lhs) |r| try retain(p.a, keep, &pending, r);
            if (n.rhs) |r| try retain(p.a, keep, &pending, r);
            if (n.call) |c| for (c.args) |r| {
                try retain(p.a, keep, &pending, r);
            };
            if (n.args) |args| for (args) |r| {
                try retain(p.a, keep, &pending, r);
            };
            if (n.variable) |v| if (v.init) |r| {
                try retain(p.a, keep, &pending, r);
            };
            if (n.field) |f| if (f.type) |r| {
                try retain(p.a, keep, &pending, r);
            };
            if (n.switch_expr) |sw| try retain(p.a, keep, &pending, sw.operand);
            if (n.prong) |pr| {
                for (pr.items) |r| try retain(p.a, keep, &pending, r);
                try retain(p.a, keep, &pending, pr.body);
            }
            if (n.conditional) |c| {
                try retain(p.a, keep, &pending, c.condition);
                try retain(p.a, keep, &pending, c.then);
                if (c.otherwise) |r| try retain(p.a, keep, &pending, r);
            }
        }
        try assignOwners(p.a, nodes.items);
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

fn retain(a: std.mem.Allocator, keep: []bool, pending: *std.ArrayList(Index), id: Index) !void {
    const index = @intFromEnum(id) - 1;
    if (keep[index]) return;
    keep[index] = true;
    try pending.append(a, id);
}

fn assignOwners(a: std.mem.Allocator, nodes: []Node) !void {
    const Frame = struct {
        span: Span = undefined,
        owner_fn: ?[]const u8 = null,
        owner_container: ?[]const u8 = null,
        block: ?Span = null,
        container: ?Span = null,
        in_test: bool = false,
    };
    const order = try a.alloc(usize, nodes.len);
    for (order, 0..) |*index, i| index.* = i;
    std.mem.sort(usize, order, nodes, struct {
        fn less(items: []Node, left: usize, right: usize) bool {
            const l = items[left].span;
            const r = items[right].span;
            return if (l.start == r.start) l.end > r.end else l.start < r.start;
        }
    }.less);
    var stack: std.ArrayList(Frame) = .empty;
    for (order) |index| {
        const n = &nodes[index];
        while (stack.items.len > 0) {
            const parent = stack.items[stack.items.len - 1].span;
            if (parent.start <= n.span.start and n.span.end <= parent.end) break;
            _ = stack.pop();
        }
        var frame: Frame = if (stack.items.len > 0) stack.items[stack.items.len - 1] else .{};
        n.owner_fn = frame.owner_fn;
        n.owner_container = frame.owner_container;
        n.block = frame.block;
        n.in_test = frame.in_test;
        if (n.variable != null) {
            n.container_level = frame.block == null or
                (frame.container != null and frame.container.?.start > frame.block.?.start);
        }
        const block = std.mem.startsWith(u8, n.tag, "block");
        const function = if (n.function) |f| f.body != null else false;
        if (n.container == null and !function and n.name_kind == null and !block) continue;
        frame.span = n.span;
        if (n.container) |name| {
            frame.owner_container = name;
            frame.container = n.span;
        }
        if (function) frame.owner_fn = n.function.?.name;
        if (n.name_kind != null) frame.in_test = true;
        if (block) frame.block = n.span;
        try stack.append(a, frame);
    }
}

fn emit(a: std.mem.Allocator, writer: *std.Io.Writer, path: []const u8, bytes: []const u8) !void {
    const source = try a.dupeZ(u8, bytes);
    var lines: std.ArrayList(usize) = .empty;
    try lines.append(a, 0);
    for (source, 0..) |c, i| if (c == '\n') {
        try lines.append(a, i + 1);
    };
    const mode: Ast.Mode = if (std.mem.endsWith(u8, path, ".zon")) .zon else .zig;
    const tree = try Ast.parse(a, source, mode);
    const spans = try a.alloc(?Span, tree.nodes.len);
    @memset(spans, null);
    const p: Parser = .{ .a = a, .tree = tree, .lines = lines.items, .spans = spans };
    const facts = if (p.tree.errors.len > 0 and !std.mem.eql(u8, path, "-")) Facts{
        .path = path,
        .source = source,
        .parse_errors = p.tree.errors.len,
        .parse_error_line = p.line(p.tree.tokenStart(p.tree.errors[0].token)),
        .nodes = &.{},
        .tokens = &.{},
        .groups = &.{},
    } else try p.collect(path);
    try std.json.Stringify.value(facts, .{ .emit_null_optional_fields = false }, writer);
}

fn emitFile(gpa: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try emit(a, writer, path, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited));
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
            var arena = std.heap.ArenaAllocator.init(init.gpa);
            defer arena.deinit();
            try emit(arena.allocator(), writer, "-", try input.interface.allocRemaining(arena.allocator(), .unlimited));
        } else if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon")) {
            if (!first) try writer.writeByte(',');
            first = false;
            try emitFile(init.gpa, io, writer, path);
        } else {
            var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(init.gpa);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
                if (!first) try writer.writeByte(',');
                first = false;
                const name = try std.fs.path.join(init.gpa, &.{ path, entry.path });
                defer init.gpa.free(name);
                try emitFile(init.gpa, io, writer, name);
            }
        }
    }
    try writer.writeAll("]\n");
    try writer.flush();
}
