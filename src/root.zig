//! WASI Preview 3 bindings for Zig components.
pub const abi = @import("runtime/abi.zig");
pub const drain = @import("runtime/async.zig").drain;
pub const deliver = @import("runtime/async.zig").deliver;
pub const stream = @import("runtime/stream.zig");
pub const wasi = @import("bindings/wasi.zig");
pub const io = @import("runtime/io.zig").current;
pub const sockets = @import("runtime/io.zig");
pub const preview1 = @import("runtime/preview1.zig");

test {
    _ = preview1;
    _ = sockets;
    _ = abi;
    _ = @import("runtime/async.zig");
    _ = @import("runtime/stream.zig");
}
