const goose = @import("goose");

const Context = @import("Context.zig");

var conn: ?goose.Connection = null;

/// Returns the shared bus connection
pub fn connection(ctx: Context) !*goose.Connection {
    if (conn == null) conn = try goose.Connection.initWithBackend(ctx.gpa, .Session, ctx.io, ctx.environ, .poll);
    return &conn.?;
}
