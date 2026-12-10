//! Take the address of each binding so Zig analyzes it even if the example never calls it.

const std = @import("std");
const wasi = @import("bindings/wasi.zig");

fn collect(comptime T: type) []const *const anyopaque {
    var out: []const *const anyopaque = &.{};
    for (std.meta.declarations(T)) |name| {
        const Decl = @TypeOf(@field(T, name));
        if (Decl == type) {
            const Inner = @field(T, name);
            switch (@typeInfo(Inner)) {
                .@"struct", .@"enum", .@"union" => out = out ++ collect(Inner),
                else => {},
            }
        } else if (@typeInfo(Decl) == .@"fn" and !@typeInfo(Decl).@"fn".is_generic) {
            out = out ++ [1]*const anyopaque{@ptrCast(&@field(T, name))};
        }
    }
    return out;
}

const all = blk: {
    @setEvalBranchQuota(10_000_000);
    const list = collect(wasi);
    break :blk list[0..list.len].*;
};

export const table: [all.len]*const anyopaque = all;
