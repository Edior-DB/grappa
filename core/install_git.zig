//! The Git collections of `grappa install`: the system `git`, run without a
//! shell, fetches into a temporary bare repository, and files are read from its
//! objects. Nothing is checked out, so no hook, filter or symlink of what was
//! fetched can act.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ.Map;

extern "c" fn isatty(fd: c_int) c_int;

/// Whether `address` is for Git to read itself, not a path on this machine.
pub fn isUrl(address: []const u8) bool {
    return std.mem.indexOf(u8, address, "://") != null or isRemote(address);
}

/// `[user@]host:path`: a `:` before any `/`.
pub fn isRemote(address: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, address, ':') orelse return false;
    const slash = std.mem.indexOfScalar(u8, address, '/') orelse address.len;
    return colon != 0 and colon < slash;
}

pub fn isCommit(word: []const u8) bool {
    if (word.len != 40 and word.len != 64) return false;
    for (word) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A file or folder of a fetched commit.
pub const Node = struct { mode: []const u8, kind: []const u8, id: []const u8, size: u64 };

/// One commit of one address.
pub const Repository = struct {
    folder: []const u8,
    commit: []const u8,
    /// Every path of the commit's tree.
    tree: std.StringArrayHashMapUnmanaged(Node) = .empty,
};

pub const Git = struct {
    a: Allocator,
    io: Io,
    environment: *const Environ,
    /// No terminal to ask on, or `--yes`.
    silent: bool = false,
    prepared: ?Environ = null,
    fetched: std.StringHashMapUnmanaged(*Repository) = .empty,
    made: usize = 0,

    fn refuse(comptime format: []const u8, args: anytype) error{Refused} {
        std.debug.print("grappa: " ++ format ++ "\n", args);
        return error.Refused;
    }

    /// The environment `git` runs in.
    fn variables(g: *Git, yes: bool) !*const Environ {
        if (g.prepared) |*ready| return ready;
        var set = try g.environment.clone(g.a);
        for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE" }) |name|
            _ = set.swapRemove(name);
        try set.put("GIT_ALLOW_PROTOCOL", "https:http:ssh:git:file");
        try set.put("LC_ALL", "C");
        g.silent = yes or isatty(0) == 0;
        if (g.silent) {
            try set.put("GIT_TERMINAL_PROMPT", "0");
            try set.put("SSH_ASKPASS_REQUIRE", "never");
            _ = set.swapRemove("GIT_ASKPASS");
            _ = set.swapRemove("SSH_ASKPASS");
        }
        g.prepared = set;
        return &g.prepared.?;
    }

    const Result = struct { ok: bool, out: []const u8, err: []const u8 };

    fn run(g: *Git, address: []const u8, args: []const []const u8, limit: usize) !Result {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(g.a, &.{ "git", "-c", "core.hooksPath=/dev/null" });
        if (g.silent) try argv.appendSlice(g.a, &.{ "-c", "core.askPass=" });
        try argv.appendSlice(g.a, args);
        const result = std.process.run(g.a, g.io, .{ .argv = argv.items, .environ_map = &g.prepared.?, .stdout_limit = .limited(limit), .stderr_limit = .limited(1024 * 1024) }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return refuse("git is not installed, and {s} is a Git address", .{address}),
            error.StreamTooLong => return refuse("{s}: git wrote too much", .{address}),
            else => return refuse("{s}: could not run git: {s}", .{ address, @errorName(err) }),
        };
        const ok = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        return .{ .ok = ok, .out = result.stdout, .err = result.stderr };
    }

    /// Fail with one line and then what git said.
    fn failed(said: []const u8, comptime format: []const u8, args: anytype) error{Refused} {
        std.debug.print("grappa: " ++ format ++ "\n", args);
        std.debug.print("{s}", .{said});
        return error.Refused;
    }

    /// ssh asks on the terminal itself unless told not to, and the user's own
    /// ssh command is left as it is.
    fn quietSsh(g: *Git, address: []const u8) !void {
        const set = &g.prepared.?;
        if (!g.silent or set.get("GIT_SSH_COMMAND") != null or set.get("GIT_SSH") != null) return;
        if ((try g.run(address, &.{ "config", "--get", "core.sshCommand" }, 64 * 1024)).ok) return;
        try set.put("GIT_SSH_COMMAND", "ssh -o BatchMode=yes");
    }

    /// An empty bare repository in `folder`.
    fn create(g: *Git, address: []const u8, folder: []const u8) !void {
        const result = try g.run(address, &.{ "init", "-q", "--bare", "--template=", folder }, 64 * 1024);
        if (!result.ok) return failed(result.err, "cannot make a repository in {s}", .{folder});
    }

    fn get(g: *Git, address: []const u8, folder: []const u8, want: []const u8, shallow: bool) !Result {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(g.a, &.{ "--git-dir", folder, "fetch", "-q", "--no-tags", "--no-recurse-submodules" });
        if (shallow) try argv.appendSlice(g.a, &.{ "--depth", "1" });
        try argv.appendSlice(g.a, &.{ "--", address, want });
        return g.run(address, argv.items, 1024 * 1024);
    }

    /// The commit that `ref`, or with none the default branch, names at
    /// `address`; with `commit`, that very one. Fetched once, into a new folder
    /// of `work`.
    pub fn open(g: *Git, address: []const u8, ref: ?[]const u8, commit: ?[]const u8, work: []const u8, yes: bool) !*const Repository {
        const key = try std.fmt.allocPrint(g.a, "{s}\x00{s}\x00{s}", .{ address, commit orelse "", ref orelse "" });
        if (g.fetched.get(key)) |ready| return ready;
        _ = try g.variables(yes);
        if (ref) |name| if (!isCommit(name)) {
            if (name.len == 0 or name[0] == '-' or !(try g.run(address, &.{ "check-ref-format", "--allow-onelevel", name }, 64 * 1024)).ok)
                return refuse("'{s}' is not a ref of Git", .{name});
        };
        try g.quietSsh(address);
        try Io.Dir.cwd().createDirPath(g.io, work);
        g.made += 1;
        var folder = try std.fmt.allocPrint(g.a, "{s}/git-{d}", .{ work, g.made });
        try g.create(address, folder);
        const want = commit orelse ref orelse "HEAD";
        var result = try g.get(address, folder, want, true);
        if (!result.ok and commit != null) {
            // A server may refuse a single commit: take the history that has it.
            g.made += 1;
            folder = try std.fmt.allocPrint(g.a, "{s}/git-{d}", .{ work, g.made });
            try g.create(address, folder);
            result = try g.get(address, folder, ref orelse "HEAD", false);
        }
        if (!result.ok) {
            if (std.mem.indexOf(u8, result.err, "couldn't find remote ref") != null)
                return failed(result.err, "there is no ref {s} in {s}", .{ ref orelse "HEAD", address });
            return failed(result.err, "cannot fetch from {s}", .{address});
        }
        const name = try std.mem.concat(g.a, u8, &.{ commit orelse "FETCH_HEAD", "^{commit}" });
        const found = try g.run(address, &.{ "--git-dir", folder, "rev-parse", "--verify", "-q", name }, 64 * 1024);
        const id = std.mem.trim(u8, found.out, "\n");
        if (!found.ok or !isCommit(id)) {
            if (commit) |wanted| return refuse("commit {s} is not in {s} any more", .{ wanted, address });
            return refuse("{s} of {s} is not a commit", .{ ref orelse "HEAD", address });
        }
        const repository = try g.a.create(Repository);
        repository.* = .{ .folder = folder, .commit = id };
        const listed = try g.run(address, &.{ "--git-dir", folder, "ls-tree", "-r", "-t", "-l", "-z", "--full-tree", id }, 64 * 1024 * 1024);
        if (!listed.ok) return failed(listed.err, "cannot list the files of {s}", .{address});
        var records = std.mem.splitScalar(u8, listed.out, 0);
        while (records.next()) |record| {
            const tab = std.mem.indexOfScalar(u8, record, '\t') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, record[0..tab], ' ');
            const mode = fields.next() orelse continue;
            const kind = fields.next() orelse continue;
            const object = fields.next() orelse continue;
            const size = std.fmt.parseInt(u64, fields.next() orelse "-", 10) catch 0;
            try repository.tree.put(g.a, record[tab + 1 ..], .{ .mode = mode, .kind = kind, .id = object, .size = size });
        }
        try g.fetched.put(g.a, key, repository);
        return repository;
    }

    /// The bytes of the blob `node`, at most `limit`.
    pub fn blob(g: *Git, repository: *const Repository, node: Node, limit: usize) ![]const u8 {
        const result = try g.run(repository.folder, &.{ "--git-dir", repository.folder, "cat-file", "blob", node.id }, limit + 1);
        if (!result.ok) return failed(result.err, "cannot read an object of {s}", .{repository.folder});
        return result.out;
    }
};
