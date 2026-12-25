const std = @import("std");
const Io = std.Io;
const root = @import("../zero.zig");
const constants = root.constants;

/// Hard limit on the directory depth that `walk` descends. Real filesystems are
/// shallow. A deeper tree is malformed or hostile input and must fail fast
/// instead of recursing without bound.
const max_walk_depth: usize = 64;
// Hard limit on the number of keys that `list` returns. An unbounded listing
// lets a store with many files exhaust request memory. Callers that need more
// must page.
const max_list_entries: usize = 100_000;

/// Local-disk file store. Keys are POSIX-style relative paths under a
/// configured root directory. `..` segments are rejected to prevent path
/// traversal outside the root.
pub const FileStoreLocal = struct {
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    max_bytes: usize = constants.DEFAULT_FILESTORE_MAX_BYTES_LOCAL,

    pub fn open(allocator: std.mem.Allocator, root_dir: []const u8) !*FileStoreLocal {
        const self = try allocator.create(FileStoreLocal);
        errdefer allocator.destroy(self);

        self.* = .{ .allocator = allocator, .root_dir = root_dir };

        // Create the root at open time, so `get` and `create` can rely on it.
        std.Io.Dir.cwd().createDirPath(root.utils.io, root_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        return self;
    }

    /// Free the `FileStoreLocal` struct. `root_dir` is a borrowed config slice, so
    /// this function releases only the struct.
    pub fn deinit(self: *FileStoreLocal, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    /// Resolve `key` to a path under `root_dir` and reject any `..` segment. The
    /// result uses `ctx.allocator` and is owned by the caller.
    fn resolve(self: *FileStoreLocal, ctx: *root.Context, key: []const u8) ![]const u8 {
        var total: usize = self.root_dir.len;
        var it = std.mem.splitScalar(u8, key, '/');
        while (it.next()) |p| {
            if (p.len == 0) continue;
            if (std.mem.eql(u8, p, "..")) return error.InvalidFilePath;
            total += 1 + p.len;
        }

        const path = try ctx.allocator.alloc(u8, total);
        errdefer ctx.allocator.free(path);

        var off: usize = 0;
        @memcpy(path[off .. off + self.root_dir.len], self.root_dir);
        off += self.root_dir.len;

        it = std.mem.splitScalar(u8, key, '/');
        while (it.next()) |p| {
            if (p.len == 0) continue;
            path[off] = '/';
            off += 1;
            @memcpy(path[off .. off + p.len], p);
            off += p.len;
        }
        return path;
    }

    pub fn get(self: *FileStoreLocal, ctx: *root.Context, key: []const u8) !?[]const u8 {
        const path = try self.resolve(ctx, key);
        defer ctx.allocator.free(path);

        const file = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer file.close(ctx.io);

        var rbuf: [8192]u8 = undefined;
        var reader = file.reader(ctx.io, &rbuf);
        const data = try reader.interface.allocRemainingAlignedSentinel(
            ctx.allocator,
            Io.Limit.limited(self.max_bytes),
            std.mem.Alignment.@"1",
            null,
        );
        return data;
    }

    pub fn create(self: *FileStoreLocal, ctx: *root.Context, key: []const u8, data: []const u8) !void {
        const path = try self.resolve(ctx, key);
        defer ctx.allocator.free(path);

        if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| {
            const dir = path[0..idx];
            std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |err| {
                if (err != error.PathAlreadyExists) return err;
            };
        }

        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data });
    }

    pub fn delete(self: *FileStoreLocal, ctx: *root.Context, key: []const u8) !void {
        const path = try self.resolve(ctx, key);
        defer ctx.allocator.free(path);
        try std.Io.Dir.cwd().deleteFile(ctx.io, path);
    }

    pub fn list(self: *FileStoreLocal, ctx: *root.Context, prefix: []const u8) ![][]const u8 {
        var out = std.array_list.Managed([]const u8).init(ctx.allocator);
        errdefer {
            for (out.items) |k| {
                ctx.allocator.free(k);
            }
            out.deinit();
        }
        try self.walk(ctx.allocator, self.root_dir, prefix, &out, 0);
        return out.toOwnedSlice();
    }

    // Paginate the same key set as `list` with a bounded, sorted result. Sorting
    // makes the offset and limit window deterministic across requests. The
    // `max_list_entries` limit in `walk` still bounds the total key count.
    pub fn listPaginated(
        self: *FileStoreLocal,
        ctx: *root.Context,
        prefix: []const u8,
        limit: usize,
        offset: usize,
    ) ![][]const u8 {
        var out = std.array_list.Managed([]const u8).init(ctx.allocator);
        errdefer {
            for (out.items) |k| {
                ctx.allocator.free(k);
            }
            out.deinit();
        }
        try self.walk(ctx.allocator, self.root_dir, prefix, &out, 0);
        std.mem.sort([]const u8, out.items, {}, lessThanKey);
        const start = @min(offset, out.items.len);
        const end = @min(start + limit, out.items.len);
        const res = try ctx.allocator.alloc([]const u8, end - start);
        var ri: usize = 0;
        for (out.items, 0..) |k, i| {
            if (i >= start and i < end) {
                res[ri] = k;
                ri += 1;
            } else {
                ctx.allocator.free(k);
            }
        }
        out.deinit();
        return res;
    }

    fn lessThanKey(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    fn walk(
        self: *FileStoreLocal,
        allocator: std.mem.Allocator,
        dir: []const u8,
        prefix: []const u8,
        out: *std.array_list.Managed([]const u8),
        depth: usize,
    ) !void {
        // Fail fast on an unexpectedly deep tree instead of recursing without bound.
        // Use a runtime check, not `std.debug.assert`, so the guard holds in
        // ReleaseFast too.
        if (depth > max_walk_depth) return error.FileStoreTooDeep;
        var d = std.Io.Dir.cwd().openDir(root.utils.io, dir, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        defer d.close(root.utils.io);

        var it = d.iterate();
        while (try it.next(root.utils.io)) |entry| {
            const child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, entry.name });
            if (entry.kind == .directory) {
                try self.walk(allocator, child, prefix, out, depth + 1);
                allocator.free(child);
                continue;
            }

            // Strip the root prefix and leading separator to get the relative key.
            if (child.len <= self.root_dir.len) continue;
            const rel = child[self.root_dir.len + 1 ..];
            if (prefix.len == 0 or std.mem.startsWith(u8, rel, prefix)) {
                try out.append(try allocator.dupe(u8, rel));
                // Bound the listing so a huge store cannot exhaust request memory.
                if (out.items.len >= max_list_entries) return error.FileStoreListTooLarge;
            }
            allocator.free(child);
        }
    }
};

test "FileStoreLocal: create/get/delete/list + path-traversal guard" {
    const ta = std.testing;
    const root_dir = ".ztmp-filestore-local";
    defer std.Io.Dir.cwd().deleteTree(root.utils.io, root_dir) catch {};

    var ctx: root.Context = undefined;
    ctx.allocator = ta.allocator;
    ctx.io = std.testing.io;

    const store = try FileStoreLocal.open(ta.allocator, root_dir);
    defer ta.allocator.destroy(store);

    try store.create(&ctx, "avatars/user1.png", "binarydata");
    try store.create(&ctx, "docs/readme.txt", "hello world");

    const got = (try store.get(&ctx, "docs/readme.txt")).?;
    defer ta.allocator.free(got);
    try ta.expectEqualStrings("hello world", got);

    const list = try store.list(&ctx, "avatars/");
    defer {
        for (list) |k| {
            ta.allocator.free(k);
        }
        ta.allocator.free(list);
    }
    try ta.expectEqual(@as(usize, 1), list.len);
    try ta.expectEqualStrings("avatars/user1.png", list[0]);

    const all = try store.list(&ctx, "");
    defer {
        for (all) |k| {
            ta.allocator.free(k);
        }
        ta.allocator.free(all);
    }
    try ta.expectEqual(@as(usize, 2), all.len);

    try store.delete(&ctx, "docs/readme.txt");
    try ta.expectEqual(@as(?[]const u8, null), try store.get(&ctx, "docs/readme.txt"));

    // Reject path traversal.
    try ta.expectError(error.InvalidFilePath, store.get(&ctx, "../escape.txt"));
    try ta.expectError(error.InvalidFilePath, store.create(&ctx, "a/../../escape.txt", "x"));
}
