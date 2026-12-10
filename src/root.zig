//! WASI Preview 3 bindings for Zig components.
pub const abi = @import("runtime/abi.zig");
pub const wasi = @import("bindings/wasi.zig");
pub const io = @import("runtime/io.zig").current;
pub const sockets = @import("runtime/io.zig");

test {
    _ = sockets;
    _ = abi;
    _ = @import("runtime/async.zig");
    _ = @import("runtime/stream.zig");
}
