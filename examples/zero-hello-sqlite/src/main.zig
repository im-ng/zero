const std = @import("std");
const zero = @import("zero");

const App = zero.App;
const Context = zero.Context;

pub const std_options: std.Options = .{
    .logFn = zero.logger.custom,
};

const Note = struct {
    id: i64,
    text: []const u8,
};

const NewNote = struct {
    text: []const u8,
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();

    const app = try App.new(allocator, init.io, init.environ_map);

    // Create the table before the server accepts requests. A fresh clone needs
    // no manual schema step.
    app.onStartup(createSchema);

    // Keep the hello-zero route.
    try app.get("/json", jsonResponse);

    try app.get("/notes", listNotes);
    try app.post("/notes", createNote);

    try app.run();

    if (gpa.detectLeaks() > 0) {
        std.process.exit(1);
    }
}

fn createSchema(ctx: *Context) !void {
    _ = try ctx.SQL.exec(ctx,
        \\CREATE TABLE IF NOT EXISTS notes (
        \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    text TEXT NOT NULL
        \\)
    , .{});
}

fn jsonResponse(ctx: *Context) !void {
    ctx.response.setStatus(.ok);
    try ctx.response.json(.{ .msg = "hello zero!" }, .{});
}

fn listNotes(ctx: *Context) !void {
    // The request arena owns the rows and text. It frees them at request end.
    const notes = try ctx.SQL.queryRows(ctx, Note, "SELECT id, text FROM notes ORDER BY id", .{});
    ctx.response.setStatus(.ok);
    try ctx.response.json(.{ .count = notes.len, .notes = notes }, .{});
}

fn createNote(ctx: *Context) !void {
    const body = (ctx.bind(NewNote) catch {
        ctx.response.setStatus(.bad_request);
        try ctx.response.json(.{ .err = "body must be JSON: {\"text\":\"...\"}" }, .{});
        return;
    }) orelse {
        ctx.response.setStatus(.bad_request);
        try ctx.response.json(.{ .err = "request body required" }, .{});
        return;
    };

    if (std.mem.trim(u8, body.text, " \t\r\n").len == 0) {
        ctx.response.setStatus(.bad_request);
        try ctx.response.json(.{ .err = "text must not be empty" }, .{});
        return;
    }

    _ = try ctx.SQL.exec(ctx, "INSERT INTO notes (text) VALUES (?)", .{body.text});
    const id = ctx.SQL.lastInsertRowID();

    ctx.response.setStatus(.created);
    try ctx.response.json(.{ .id = id, .text = body.text }, .{});
}
