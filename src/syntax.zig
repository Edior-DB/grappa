const std = @import("std");
const front = @import("frontend.zig");
const Node = front.Node;

pub const Parameter = struct {
    name: []const u8,
    optional: bool,
    type_name: ?[]const u8 = null,
    default: ?*Node = null,
};

pub fn signature(a: std.mem.Allocator, path: []const u8, diagnostic: *front.Diagnostic, nodes: []*Node) front.Error![]const Parameter {
    const reader: Signature = .{ .a = a, .path = path, .diagnostic = diagnostic };
    var params: std.ArrayList(Parameter) = .empty;
    var optional = false;
    for (nodes) |node| try reader.extractParam(&params, &optional, node);
    return params.toOwnedSlice(a);
}

const Signature = struct {
    a: std.mem.Allocator,
    path: []const u8,
    diagnostic: *front.Diagnostic,

    fn fail(reader: Signature, node: *Node, message: []const u8) front.Error {
        reader.diagnostic.* = .{ .loc = node.loc, .message = message, .source = reader.path };
        return error.Syntax;
    }

    fn extractParam(reader: Signature, params: *std.ArrayList(Parameter), optional: *bool, node: *Node) front.Error!void {
        if (node.data == .binary and node.data.binary.op == .pipe) {
            try reader.extractParam(params, optional, node.data.binary.a);
            optional.* = true;
            return reader.extractParam(params, optional, node.data.binary.b);
        }
        var name = bareName(node);
        var type_name: ?[]const u8 = null;
        var default: ?*Node = null;
        if (node.data == .assign) {
            const assign = node.data.assign;
            const value = assign.value;
            name = bareName(assign.target);
            if (assign.op == .default) {
                switch (value.data) {
                    .nil, .boolean, .string, .integer, .decimal, .unary => {},
                    else => return reader.fail(value, "expected a literal default value"),
                }
                optional.* = true;
                default = value;
            } else if (assign.op == .assign) {
                // The expression grammar parses x=N|y=N as x=((N|y)=N).
                // In a signature, the pipe introduces the optional parameter y.
                if (value.data == .assign and value.data.assign.target.data == .binary and
                    value.data.assign.target.data.binary.op == .pipe)
                {
                    const pair = value.data.assign.target.data.binary;
                    const type_left = bareName(pair.a) orelse return reader.fail(pair.a, "expected an argument type");
                    const left_name = name orelse return reader.fail(node, "expected an argument name");
                    try reader.pushParam(params, node, .{ .name = left_name, .optional = optional.*, .type_name = type_left });
                    optional.* = true;
                    var next = value.*;
                    next.data.assign.target = pair.b;
                    return reader.extractParam(params, optional, &next);
                }
                if (value.data == .binary and value.data.binary.op == .pipe) {
                    const pair = value.data.binary;
                    const type_left = bareName(pair.a) orelse return reader.fail(pair.a, "expected an argument type");
                    const arg = name orelse return reader.fail(node, "expected an argument name");
                    try reader.pushParam(params, node, .{ .name = arg, .optional = optional.*, .type_name = type_left });
                    optional.* = true;
                    return reader.extractParam(params, optional, pair.b);
                }
                type_name = bareName(value) orelse return reader.fail(value, "expected an argument type");
            } else return reader.fail(node, "invalid parameter");
        }
        try reader.pushParam(params, node, .{ .name = name orelse return reader.fail(node, "expected an argument name"), .optional = optional.*, .type_name = type_name, .default = default });
    }

    fn pushParam(reader: Signature, params: *std.ArrayList(Parameter), node: *Node, param: Parameter) front.Error!void {
        for (params.items) |existing| if (std.mem.eql(u8, existing.name, param.name)) return reader.fail(node, "duplicate argument name");
        try params.append(reader.a, param);
    }
};

pub fn bareName(node: *Node) ?[]const u8 {
    if (node.data != .name) return null;
    const msg = node.data.name;
    return if (msg.receiver == null and msg.args == null and !msg.path and !msg.query) msg.name else null;
}

pub fn operatorOperand(node: *Node) *Node {
    if (node.data == .tuple and node.data.tuple.len == 1 and node.data.tuple[0].data != .assign)
        return node.data.tuple[0];
    return node;
}
