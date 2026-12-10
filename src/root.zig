//! WASI Preview 3 bindings for Zig components.
pub const abi = @import("runtime/abi.zig");
pub const wasi = @import("bindings/wasi.zig");

test {
    _ = abi;
    _ = @import("runtime/async.zig");
    _ = @import("runtime/stream.zig");
}
