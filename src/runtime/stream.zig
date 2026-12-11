//! Canonical ABI operations for Preview 3 streams and futures.
const std = @import("std");
const abi = @import("abi.zig");
const async_calls = @import("async.zig");

const blocked = std.math.maxInt(u32);
pub const Error = error{ Closed, Timeout };

fn intrinsic(comptime F: type, comptime module: []const u8, comptime name: []const u8) *const F {
    return @extern(*const F, .{ .library_name = module, .name = name });
}

// Dropped(n) can deliver the last n bytes and signal EOF in one read.
// Reading that endpoint again traps.
var closed: std.AutoHashMapUnmanaged(u32, void) = .empty;
const dropped = 1;

pub fn recordStatus(handle: u32, status: u32) void {
    if (status & 15 == dropped) closed.put(abi.heap, handle, {}) catch @panic("OOM");
}

fn dropStream(comptime raw: *const fn (i32) callconv(.c) void) *const fn (i32) callconv(.c) void {
    return &struct {
        fn drop(handle: i32) callconv(.c) void {
            _ = closed.remove(@bitCast(handle));
            raw(handle);
        }
    }.drop;
}

fn transfer(comptime is_stream: bool, handle: u32, initial: u32, cancel: anytype, timeout_ns: ?u64) Error!usize {
    const status = if (initial == blocked)
        async_calls.waitEvent(handle, null, timeout_ns) orelse cancel(handle)
    else
        initial;
    if (is_stream) recordStatus(handle, status);
    return transferred(status);
}

// If cancellation races a transfer the high bits can still report data.
fn transferred(status: u32) Error!usize {
    const n = status >> 4;
    if (n != 0) return n;
    return switch (status & 15) {
        0 => 0,
        1 => error.Closed,
        2 => error.Timeout,
        else => @panic("invalid stream status"),
    };
}

pub fn TypedFuture(comptime T: type, comptime module: []const u8, comptime index: usize, comptime name: []const u8) type {
    const suffix = std.fmt.comptimePrint("{d}]{s}", .{ index, name });
    return enum(u32) {
        _,
        const Self = @This();
        pub const resource_drop = intrinsic(
            fn (i32) callconv(.c) void,
            module,
            "[future-drop-readable-" ++ suffix,
        );
        const read = intrinsic(
            fn (u32, [*]u8) callconv(.c) u32,
            module,
            "[async-lower][future-read-" ++ suffix,
        );
        const cancel = intrinsic(
            fn (u32) callconv(.c) u32,
            module,
            "[future-cancel-read-" ++ suffix,
        );

        /// Consumes the future and passes its result to `handler` during `drain`.
        pub fn continueWith(self: Self, comptime handler: anytype, data: anytype) void {
            const State = struct {
                future: Self,
                buf: [abi.sizeOf(T)]u8 align(abi.alignOf(T)),
                data: @TypeOf(data),
                fn done(status: u32, state: *@This()) void {
                    abi.drop(Self, state.future);
                    const result: Error!T = if (transferred(status)) |_| abi.load(T, &state.buf) else |err| err;
                    handler(result, state.data);
                }
            };
            const state = abi.arena().create(State) catch @panic("OOM");
            state.* = .{ .future = self, .buf = undefined, .data = data };
            const handle = @backingInt(self);
            const pending = async_calls.transfer(.future_read, handle, read(handle, &state.buf), cancel);
            pending.op.payload = &state.buf;
            pending.op.discard_payload = discard;
            pending.continueWith(State.done, state);
        }

        fn discard(status: u32, bytes: [*]u8) void {
            _ = transferred(status) catch return;
            _ = abi.load(T, bytes);
        }

        pub const Writer = enum(u32) {
            _,
            pub const resource_drop = intrinsic(
                fn (i32) callconv(.c) void,
                module,
                "[future-drop-writable-" ++ suffix,
            );
            const write = intrinsic(
                fn (u32, [*]u8) callconv(.c) u32,
                module,
                "[async-lower][future-write-" ++ suffix,
            );
            const stop = intrinsic(
                fn (u32) callconv(.c) u32,
                module,
                "[future-cancel-write-" ++ suffix,
            );

            pub fn resolve(self: Writer, value: T) void {
                const buf = abi.arena().alignedAlloc(u8, .fromByteUnits(abi.alignOf(T)), abi.sizeOf(T)) catch @panic("OOM");
                abi.store(T, value, buf.ptr);
                const handle = @backingInt(self);
                async_calls.transfer(.future_write, handle, write(handle, buf.ptr), stop).continueWith(done, self);
            }

            fn done(_: u32, self: Writer) void {
                abi.drop(Writer, self);
            }
        };

        pub fn pipe() struct { Self, Writer } {
            const create = intrinsic(fn () callconv(.c) u64, module, "[future-new-" ++ suffix);
            return ends(Self, Writer, create());
        }

        /// Consumes the future, including on error.
        pub fn wait(self: Self) Error!T {
            defer abi.drop(Self, self);
            var buf: [abi.sizeOf(T)]u8 align(abi.alignOf(T)) = undefined;
            const handle = @backingInt(self);
            _ = try transfer(false, handle, read(handle, &buf), cancel, null);
            return abi.load(T, &buf);
        }
    };
}

pub fn Stream(comptime T: type, comptime module: []const u8, comptime index: usize, comptime name: []const u8) type {
    const suffix = std.fmt.comptimePrint("{d}]{s}", .{ index, name });
    return enum(u32) {
        _,
        const Self = @This();
        pub const resource_drop = dropStream(intrinsic(
            fn (i32) callconv(.c) void,
            module,
            "[stream-drop-readable-" ++ suffix,
        ));
        const read_raw = intrinsic(
            fn (u32, [*]u8, usize) callconv(.c) u32,
            module,
            "[async-lower][stream-read-" ++ suffix,
        );
        const cancel = intrinsic(
            fn (u32) callconv(.c) u32,
            module,
            "[stream-cancel-read-" ++ suffix,
        );

        /// The host may write to `bytes` until the transfer completes or is cancelled.
        pub fn readAsync(self: Self, bytes: []u8) Transfer {
            if (T != u8) @compileError("expected byte stream");
            const h = @backingInt(self);
            const initial = if (closed.contains(h)) dropped else read_raw(h, bytes.ptr, bytes.len);
            return .{ .pending = async_calls.transfer(.stream_read, h, initial, cancel) };
        }

        pub fn read(self: Self, bytes: []u8, timeout_ns: ?u64) Error!usize {
            if (T != u8) @compileError("use next for non-byte streams");
            if (bytes.len == 0) return 0;
            const handle = @backingInt(self);
            if (closed.contains(handle)) return error.Closed;
            return transfer(true, handle, read_raw(handle, bytes.ptr, bytes.len), cancel, timeout_ns);
        }

        pub fn next(self: Self, timeout_ns: ?u64) Error!T {
            var buf: [abi.sizeOf(T)]u8 align(abi.alignOf(T)) = undefined;
            const handle = @backingInt(self);
            if (closed.contains(handle)) return error.Closed;
            if (try transfer(true, handle, read_raw(handle, &buf, 1), cancel, timeout_ns) != 1) return error.Closed;
            return abi.load(T, &buf);
        }

        pub const Writer = enum(u32) {
            _,
            pub const resource_drop = dropStream(intrinsic(
                fn (i32) callconv(.c) void,
                module,
                "[stream-drop-writable-" ++ suffix,
            ));
            const write_raw = intrinsic(
                fn (u32, [*]const u8, usize) callconv(.c) u32,
                module,
                "[async-lower][stream-write-" ++ suffix,
            );
            const cancel_write = intrinsic(
                fn (u32) callconv(.c) u32,
                module,
                "[stream-cancel-write-" ++ suffix,
            );

            /// Keep `bytes` alive and unchanged until the transfer completes or is cancelled.
            pub fn writeAsync(self: Writer, bytes: []const u8) Transfer {
                if (T != u8) @compileError("expected byte stream");
                const h = @backingInt(self);
                const initial = if (closed.contains(h)) dropped else write_raw(h, bytes.ptr, bytes.len);
                return .{ .pending = async_calls.transfer(.stream_write, h, initial, cancel_write) };
            }

            pub fn write(self: Writer, data: []const u8, timeout_ns: ?u64) Error!usize {
                if (T != u8) @compileError("expected byte stream");
                if (data.len == 0) return 0;
                const handle = @backingInt(self);
                if (closed.contains(handle)) return error.Closed;
                return transfer(true, handle, write_raw(handle, data.ptr, data.len), cancel_write, timeout_ns);
            }
        };

        pub fn pipe() struct { Self, Writer } {
            const create = intrinsic(fn () callconv(.c) u64, module, "[stream-new-" ++ suffix);
            return ends(Self, Writer, create());
        }
    };
}

test "a final chunk survives stream closure or cancellation" {
    try std.testing.expectEqual(17, try transferred((17 << 4) | 1));
    try std.testing.expectEqual(3, try transferred((3 << 4) | 2));
    try std.testing.expectError(error.Closed, transferred(1));
    try std.testing.expectError(error.Timeout, transferred(2));
}

fn ends(comptime Reader: type, comptime Writer: type, pair: u64) struct { Reader, Writer } {
    const r: Reader = @fromBackingInt(@truncate(pair));
    const w: Writer = @fromBackingInt(@truncate(pair >> 32));
    abi.track(Reader, r);
    abi.track(Writer, w);
    return .{ r, w };
}

pub const Transfer = struct {
    pending: abi.Pending(u32),
    pub fn continueWith(self: Transfer, comptime handler: anytype, data: anytype) void {
        const Glue = struct {
            fn done(status: u32, context: @TypeOf(data)) void {
                handler(transferred(status), context);
            }
        };
        self.pending.continueWith(Glue.done, data);
    }
    pub fn cancel(self: Transfer) void {
        self.pending.cancel();
    }
};

/// Consumes `reader` and passes the bytes to `handler` in the current call arena.
/// Reports `error.TooLarge` if the stream exceeds `limit` bytes.
pub fn readAll(reader: anytype, limit: usize, comptime handler: anytype, data: anytype) void {
    const State = struct {
        reader: @TypeOf(reader),
        data: @TypeOf(data),
        limit: usize,
        bytes: std.ArrayList(u8) = .empty,
        buf: [16384]u8 = undefined,

        fn more(self: *@This()) void {
            const n = @min(self.buf.len, (self.limit - self.bytes.items.len) +| 1);
            self.reader.readAsync(self.buf[0..n]).continueWith(done, self);
        }
        fn done(result: Error!usize, self: *@This()) void {
            const n = result catch |err| {
                abi.drop(@TypeOf(reader), self.reader);
                if (err == error.Closed) return handler(self.bytes.items, self.data);
                return handler(error.ReadFailed, self.data);
            };
            if (n > self.limit - self.bytes.items.len or n == 0) {
                abi.drop(@TypeOf(reader), self.reader);
                return handler(error.TooLarge, self.data);
            }
            self.bytes.appendSlice(abi.arena(), self.buf[0..n]) catch {
                abi.drop(@TypeOf(reader), self.reader);
                return handler(error.OutOfMemory, self.data);
            };
            if (closed.contains(@backingInt(self.reader))) {
                abi.drop(@TypeOf(reader), self.reader);
                return handler(self.bytes.items, self.data);
            }
            self.more();
        }
    };
    const state = abi.arena().create(State) catch {
        abi.drop(@TypeOf(reader), reader);
        return async_calls.deliver(handler, @as(ReadResult, error.OutOfMemory), data);
    };
    state.* = .{ .reader = reader, .data = data, .limit = limit };
    state.more();
}

pub const ReadResult = error{ ReadFailed, TooLarge, OutOfMemory }![]const u8;

test "readAll delivers a final chunk without trying to read a dropped endpoint" {
    const Reader = enum(u32) {
        _,
        var reads: usize = 0;
        pub const resource_drop = dropStream(released);

        fn released(_: i32) callconv(.c) void {}
        fn stop(_: u32) callconv(.c) u32 {
            return 2;
        }

        fn readAsync(self: @This(), bytes: []u8) Transfer {
            reads += 1;
            bytes[0] = 'x';
            return .{ .pending = async_calls.transfer(.stream_read, @backingInt(self), (1 << 4) | dropped, stop) };
        }

        fn received(result: ReadResult, bytes: *[]const u8) void {
            bytes.* = result catch "";
        }
    };
    abi.beginCall();
    defer abi.endCall();
    var bytes: []const u8 = "";
    readAll(@as(Reader, @fromBackingInt(25)), 1, Reader.received, &bytes);
    const node = abi.calls().pop().?;
    node.run(node);
    try std.testing.expectEqualStrings("x", bytes);
    try std.testing.expectEqual(1, Reader.reads);
    try std.testing.expect(!closed.contains(25));
}

test "discarding a delivered future releases its payload exactly once" {
    const Resource = enum(u32) {
        _,
        var releases: usize = 0;
        pub const resource_drop = &release;
        fn release(_: i32) callconv(.c) void {
            releases += 1;
        }
        fn stop(_: u32) callconv(.c) u32 {
            return 0;
        }
    };
    const F = TypedFuture(Resource, "test", 0, "receive");
    abi.beginCall();
    var buf = [_]u8{ 42, 0, 0, 0 };
    const call = async_calls.transfer(.future_read, 7, blocked, Resource.stop);
    call.op.payload = &buf;
    call.op.discard_payload = F.discard;
    call.cancel();
    call.cancel();
    abi.endCall();
    try std.testing.expectEqual(1, Resource.releases);
}
