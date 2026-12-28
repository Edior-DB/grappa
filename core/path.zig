// Pure, allocation-explicit path operations for `Path` (shell-objects.md §4).
// No I/O, no global state, no libc. Strings are raw bytes, never validated.
//
// Precondition: no function accepts an empty path or one containing NUL; the
// runtime rejects both at `Path` construction (`invalid path`).

const std = @import("std");

/// Final component: trailing slashes stripped, then the bytes after the last
/// '/'. An all-slash path yields "/". No '/' yields the path itself.
pub fn basename(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    const trimmed = p[0..end];
    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |i| {
        if (i + 1 == trimmed.len) return "/";
        return trimmed[i + 1 ..];
    }
    return trimmed;
}

/// Everything above the final component, trailing slashes stripped. Nothing
/// above: "/" when absolute, "." otherwise. Not normalized.
pub fn dirname(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    const trimmed = p[0..end];
    const root: []const u8 = if (p[0] == '/') "/" else ".";
    const i = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse
        return allocator.dupe(u8, root);
    var parent_end = i;
    while (parent_end > 1 and trimmed[parent_end - 1] == '/') parent_end -= 1;
    if (parent_end == 0) return allocator.dupe(u8, root);
    return allocator.dupe(u8, trimmed[0..parent_end]);
}

/// Append `other` with one '/' separator unless one is already implied: the
/// base ends in '/', is exactly "/", or `other` begins with '/'. Nothing else
/// of `other` is inspected.
pub fn join(allocator: std.mem.Allocator, base: []const u8, other: []const u8) ![]u8 {
    var sep: []const u8 = "";
    if (base[base.len - 1] != '/' and !(base.len == 1 and base[0] == '/') and other[0] != '/') sep = "/";
    const out = try allocator.alloc(u8, base.len + sep.len + other.len);
    errdefer allocator.free(out);
    @memcpy(out[0..base.len], base);
    @memcpy(out[base.len .. base.len + sep.len], sep);
    @memcpy(out[base.len + sep.len ..], other);
    return out;
}

/// Lexical normalization: drops empty and "." components, resolves ".."
/// against the previous component, collapses separators, strips trailing
/// slashes. Unresolvable leading ".." stay. Empty result: "." or "/".
pub fn normalize(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    const absolute = p[0] == '/';
    var stack = std.ArrayList([]const u8).empty;
    defer stack.deinit(allocator);
    var parts = std.mem.splitScalar(u8, p, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (stack.items.len > 0 and !std.mem.eql(u8, stack.items[stack.items.len - 1], "..")) {
                _ = stack.pop();
            } else if (!absolute) {
                try stack.append(allocator, part);
            }
            continue;
        }
        try stack.append(allocator, part);
    }
    if (stack.items.len == 0) return allocator.dupe(u8, if (absolute) "/" else ".");
    var total: usize = if (absolute) 1 else 0;
    for (stack.items, 0..) |part, i| total += part.len + @intFromBool(i > 0);
    const out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    var at: usize = 0;
    if (absolute) {
        out[0] = '/';
        at = 1;
    }
    for (stack.items, 0..) |part, i| {
        if (i > 0) {
            out[at] = '/';
            at += 1;
        }
        @memcpy(out[at .. at + part.len], part);
        at += part.len;
    }
    return out;
}

/// Absolute `p` normalizes alone; relative `p` joins `base` then normalizes.
/// Pure: the caller supplies the base (the runtime passes the process cwd).
pub fn resolve(allocator: std.mem.Allocator, base: []const u8, p: []const u8) ![]u8 {
    if (p[0] == '/') return normalize(allocator, p);
    const joined = try join(allocator, base, p);
    defer allocator.free(joined);
    return normalize(allocator, joined);
}

fn expectName(p: []const u8, want: []const u8) !void {
    try std.testing.expectEqualStrings(want, basename(p));
}

fn expectDir(p: []const u8, want: []const u8) !void {
    const got = try dirname(std.testing.allocator, p);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn expectJoin(base: []const u8, other: []const u8, want: []const u8) !void {
    const got = try join(std.testing.allocator, base, other);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn expectNorm(p: []const u8, want: []const u8) !void {
    const got = try normalize(std.testing.allocator, p);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn expectResolve(base: []const u8, p: []const u8, want: []const u8) !void {
    const got = try resolve(std.testing.allocator, base, p);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "basename" {
    try expectName("/", "/");
    try expectName("a/b/", "b");
    try expectName("a/b", "b");
    try expectName(".", ".");
    try expectName("..", "..");
    try expectName("foo", "foo");
    try expectName("///", "/");
    try expectName("a/.../b", "b");
    try expectName("...", "...");
    try expectName("notes/draft.txt", "draft.txt");
}

test "dirname" {
    try expectDir("/", "/");
    try expectDir("/x", "/");
    try expectDir("foo", ".");
    try expectDir("a/b", "a");
    try expectDir("a/./b", "a/.");
    try expectDir("a/b/", "a");
    try expectDir("notes/draft.txt", "notes");
    try expectDir("a//b", "a");
    try expectDir("/a/b", "/a");
    try expectDir("a/.../b", "a/...");
}

test "join" {
    try expectJoin("/a", "/b", "/a/b");
    try expectJoin("a", "/b", "a/b");
    try expectJoin("a/", "/b", "a//b");
    try expectJoin("notes", "draft.txt", "notes/draft.txt");
    try expectJoin("/a/", "b", "/a/b");
    try expectJoin("/", "b", "/b");
    try expectJoin("a", "b/c", "a/b/c");
}

test "normalize" {
    try expectNorm("./notes/../draft.txt", "draft.txt");
    try expectNorm("a//b", "a/b");
    try expectNorm("a/b/..", "a");
    try expectNorm("a/b/../..", ".");
    try expectNorm("a/../../b", "../b");
    try expectNorm("/a/../../b", "/b");
    try expectNorm("/", "/");
    try expectNorm("///", "/");
    try expectNorm("a/b/", "a/b");
    try expectNorm("..", "..");
    try expectNorm(".", ".");
    try expectNorm("a/.../b", "a/.../b");
    try expectNorm("/..", "/");
    try expectNorm("/../a", "/a");
    try expectNorm("a/./b/./c", "a/b/c");
    try expectNorm("../a/../..", "../..");
    try expectNorm("../../a", "../../a");
}

test "resolve" {
    try expectResolve("/tmp", "draft.txt", "/tmp/draft.txt");
    try expectResolve("/tmp", "/abs/../x", "/x");
    try expectResolve("/tmp/", "./a/b", "/tmp/a/b");
    try expectResolve("/", "a", "/a");
    try expectResolve("/tmp", "../../../a", "/a");
    try expectResolve("rel", "a", "rel/a");
}

test "allocator ownership" {
    const allocator = std.testing.allocator;
    const got = try normalize(allocator, "a/../b");
    defer allocator.free(got);
    try std.testing.expectEqualStrings("b", got);
}
