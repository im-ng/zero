const std = @import("std");
const zero = @import("zero");

const App = zero.App;
const Context = zero.Context;
const utils = zero.utils;

pub const std_options: std.Options = .{
    .logFn = zero.logger.custom,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();
    _ = gpa.detectLeaks();

    const app = try App.new(allocator, init.io, init.environ_map);

    // Register a local file store rooted at `./data/uploads`. When `FILE_STORE_ROOT`
    // is set in config, the framework also registers it as the default store.
    try app.addFileStore("uploads", .local, .{ .root = "./data/uploads" });

    try app.get("/", indexHandler);
    try app.post("/upload", uploadHandler);
    try app.get("/download/:name", downloadHandler);

    try app.run();
}

fn indexHandler(ctx: *Context) !void {
    ctx.response.setStatus(.ok);
    ctx.response.header("content-type", "text/html");
    ctx.response.body =
        \\<h1>Upload a file</h1>
        \\<form method=post action=/upload enctype="multipart/form-data">
        \\  <input type=file name=file required>
        \\  <button type=submit>Upload</button>
        \\</form>
    ;
}

fn uploadHandler(ctx: *Context) !void {
    const f = (try ctx.getFile("file")) orelse {
        ctx.response.setStatus(.bad_request);
        try ctx.json(.{ .@"error" = "no 'file' field in multipart form" });
        return;
    };

    // Save the uploaded bytes in the `uploads` store under the filename.
    try ctx.saveFileToStore("uploads", f.filename, f.data);

    try ctx.json(.{ .stored = f.filename, .bytes = f.size });
}

fn downloadHandler(ctx: *Context) !void {
    const name = ctx.param("name");
    // The request arena owns `data`. Write it through `response.writer()` instead
    // of `response.body`, so it is flushed before the arena is reset.
    const data = (try ctx.getFileFromStore("uploads", name)) orelse {
        ctx.response.setStatus(.not_found);
        return;
    };

    ctx.response.header("content-type", "application/octet-stream");
    const disp = try std.fmt.allocPrint(ctx.allocator, "attachment; filename=\"{s}\"", .{name});
    ctx.response.header("content-disposition", disp);
    ctx.response.setStatus(.ok);
    try ctx.response.writer().writeAll(data);
}
