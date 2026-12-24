const std = @import("std");
const model = @import("model.zig");

const ConfigError = model.ConfigError;

// YAML value model (strict block-mapping subset).
pub const Value = union(enum) {
    null_value,
    boolean: bool,
    integer: i64,
    string: []const u8,
    list: []Value,
    mapping: []MappingEntry,
};

pub const MappingEntry = struct {
    key: []const u8,
    value: Value,
};

const Line = struct {
    indent: usize,
    content: []const u8,
};

pub fn parseYaml(arena: std.mem.Allocator, text: []const u8) ConfigError!Value {
    var lines = std.ArrayList(Line).empty;

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const stripped = stripComment(raw);
        const trimmed = std.mem.trim(u8, stripped, " \t\r");
        if (trimmed.len == 0) continue;
        try lines.append(arena, .{ .indent = countIndent(raw), .content = trimmed });
    }
    if (lines.items.len == 0) return error.InvalidYaml;

    var p = Parser{ .arena = arena, .lines = lines.items, .pos = 0 };
    const root = try p.parseMapping(lines.items[0].indent);
    if (p.pos != lines.items.len) return error.InvalidYaml;
    return root;
}

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []Line,
    pos: usize,

    fn peek(self: *Parser) ?Line {
        if (self.pos < self.lines.len) return self.lines[self.pos];
        return null;
    }

    fn parseMapping(self: *Parser, indent: usize) ConfigError!Value {
        var entries = std.ArrayList(MappingEntry).empty;
        while (self.peek()) |line| {
            if (line.indent < indent) break;
            if (line.indent > indent) return error.InvalidYaml;
            const kv = splitKeyValue(line.content) orelse return error.InvalidYaml;
            self.pos += 1;

            var value: Value = undefined;
            if (kv.value.len > 0) {
                value = try self.parseScalar(kv.value);
            } else if (self.peek()) |next| {
                if (next.indent > indent) {
                    value = try self.parseMapping(next.indent);
                } else {
                    value = .null_value;
                }
            } else {
                value = .null_value;
            }
            try entries.append(self.arena, .{ .key = kv.key, .value = value });
        }
        return .{ .mapping = entries.items };
    }

    fn parseScalar(self: *Parser, text: []const u8) ConfigError!Value {
        if (text.len == 0) return .null_value;
        if (std.mem.eql(u8, text, "null") or std.mem.eql(u8, text, "~")) return .null_value;
        if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
        if (text[0] == '"' or text[0] == '\'') return .{ .string = try self.unquote(text) };
        if (text[0] == '[') return .{ .list = try self.parseFlowList(text) };
        if (std.fmt.parseInt(i64, text, 10)) |n| {
            return .{ .integer = n };
        } else |_| {
            return .{ .string = text };
        }
    }

    fn unquote(self: *Parser, text: []const u8) ConfigError![]const u8 {
        if (text.len < 2) return error.InvalidYaml;
        const q = text[0];
        if (text[text.len - 1] != q) return error.InvalidYaml;
        return self.arena.dupe(u8, text[1 .. text.len - 1]);
    }

    fn parseFlowList(self: *Parser, text: []const u8) ConfigError![]Value {
        if (text.len < 2 or text[text.len - 1] != ']') return error.InvalidYaml;
        const inner = std.mem.trim(u8, text[1 .. text.len - 1], " \t");
        if (inner.len == 0) return &.{};
        var list = std.ArrayList(Value).empty;
        var it = std.mem.splitScalar(u8, inner, ',');
        while (it.next()) |item| {
            const s = std.mem.trim(u8, item, " \t");
            if (s.len == 0) return error.InvalidYaml;
            try list.append(self.arena, try self.parseScalar(s));
        }
        return list.items;
    }
};

fn countIndent(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    return i;
}

fn stripComment(line: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (in_double) {
            if (ch == '"') in_double = false;
        } else if (in_single) {
            if (ch == '\'') in_single = false;
        } else if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t')) {
            return line[0..i];
        }
    }
    return line;
}

fn splitKeyValue(content: []const u8) ?struct { key: []const u8, value: []const u8 } {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        const ch = content[i];
        if (in_double) {
            if (ch == '"') in_double = false;
        } else if (in_single) {
            if (ch == '\'') in_single = false;
        } else if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == ':') {
            return .{
                .key = std.mem.trim(u8, content[0..i], " \t"),
                .value = std.mem.trim(u8, content[i + 1 ..], " \t"),
            };
        }
    }
    return null;
}
