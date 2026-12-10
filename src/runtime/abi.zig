//! Canonical ABI lowering and lifting for generated Zig bindings.
//!
//! WIT to Zig type mapping
//!   string, list<T>   []const u8, []const T
//!   record, tuple     struct, tuple
//!   variant, result   union(enum)
//!   option<T>         ?T
//!   enum              enum(uN)
//!   flags             packed struct(uN) of bools
//!   future            Future or TypedFuture(T, ...)
//!   own<R>            non-exhaustive enum(u32)
//!   borrow<R>         Borrowed(R), parameters only

const std = @import("std");
const builtin = @import("builtin");

pub fn Result(comptime T: type, comptime E: type) type {
    return union(enum) { ok: T, err: E };
}

const is_wasm = builtin.cpu.arch == .wasm32;
const backing = if (is_wasm) std.heap.wasm_allocator else std.heap.page_allocator;

/// For memory that outlives the current call.
pub const heap = backing;

const async_calls = @import("async.zig");
pub const Stream = @import("stream.zig").Stream;
pub const TypedFuture = @import("stream.zig").TypedFuture;
pub const Pending = async_calls.Pending;

// A suspended task can resume after unrelated exports have finished.
pub const Scope = struct {
    memory: std.heap.ArenaAllocator = .init(backing),
    tracked: std.ArrayList(Tracked) = .empty,
    frames: std.ArrayList(Frame) = .empty,

    pub fn deinit(self: *Scope) void {
        self.memory.deinit();
        self.tracked.deinit(backing);
        self.frames.deinit(backing);
    }
};

const Frame = struct {
    first: usize,
    calls: async_calls.Calls = .{},
};

var root_scope: Scope = .{};
var active = &root_scope;

// Wasmtime may write a list result before waking its task, when a different
// arena is active. Keep these allocations independent until liftSlice sees them.
const Delivery = struct {
    bytes: []u8,
    alignment: std.mem.Alignment,

    fn free(self: Delivery) void {
        backing.rawFree(self.bytes, self.alignment, @returnAddress());
    }
};

var suspended: usize = 0;
var deliveries: std.AutoHashMapUnmanaged(usize, Delivery) = .empty;

pub fn suspendTask() void {
    suspended += 1;
}

pub fn resumeTask() void {
    suspended -= 1;
}

pub fn activate(scope: *Scope) *Scope {
    const previous = active;
    active = scope;
    return previous;
}

pub fn calls() *async_calls.Calls {
    return currentCalls().?;
}

/// Reactor constructors can run before the first export frame.
pub fn currentCalls() ?*async_calls.Calls {
    if (active.frames.items.len == 0) return null;
    return &active.frames.items[active.frames.items.len - 1].calls;
}

/// The outermost export resets this arena on return. Copy any slices you need later.
pub fn arena() std.mem.Allocator {
    return active.memory.allocator();
}

const DropFn = *const fn (i32) callconv(.c) void;
pub const Tracked = struct { handle: u32, drop: DropFn };

pub fn track(comptime T: type, handle: T) void {
    active.tracked.append(backing, .{ .handle = @backingInt(handle), .drop = T.resource_drop }) catch @panic("OOM");
}

fn trackedIndex(comptime T: type, handle: T) ?usize {
    var i = active.tracked.items.len;
    while (i > 0) {
        i -= 1;
        const item = active.tracked.items[i];
        if (item.handle == @backingInt(handle) and item.drop == T.resource_drop) {
            return i;
        }
    }
    return null;
}

pub fn isTracked(comptime T: type, handle: T) bool {
    return trackedIndex(T, handle) != null;
}

fn untrack(comptime T: type, handle: T) void {
    const i = trackedIndex(T, handle) orelse return;
    _ = active.tracked.orderedRemove(i);
    for (active.frames.items) |*frame| {
        if (frame.first > i) frame.first -= 1;
    }
}

/// Excludes `handle` from automatic cleanup at the end of this call.
/// The caller must eventually call `deinit` or transfer ownership.
pub fn keep(comptime T: type, handle: T) void {
    untrack(T, handle);
}

pub fn drop(comptime T: type, handle: T) void {
    untrack(T, handle);
    T.resource_drop(@bitCast(@backingInt(handle)));
}

/// A unit future returned by the host. The callback owns its readable end.
pub const Future = enum(u32) {
    _,

    extern "$root" fn @"[future-drop-readable-unit]"(handle: i32) void;
    extern "$root" fn @"[async-lower][future-read-unit]"(handle: u32, address: u32) u32;
    extern "$root" fn @"[future-cancel-read-unit]"(handle: u32) u32;
    pub const resource_drop = &@"[future-drop-readable-unit]";

    /// Waits for completion and consumes the future.
    pub fn wait(self: Future) error{Cancelled}!void {
        defer drop(Future, self);
        const blocked = std.math.maxInt(u32);
        const handle = @backingInt(self);
        var status = @"[async-lower][future-read-unit]"(handle, 0);
        if (status == blocked) status = async_calls.waitEvent(handle, null, null) orelse @"[future-cancel-read-unit]"(handle);
        if (status != 0) return error.Cancelled;
    }
};

/// A resource passed to the callee without transferring ownership.
pub fn Borrowed(comptime T: type) type {
    return struct {
        handle: T,

        pub const wit_borrowed = {};
    };
}

pub fn borrow(handle: anytype) Borrowed(@TypeOf(handle)) {
    return .{ .handle = handle };
}

fn isBorrowed(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "wit_borrowed");
}

pub const Stats = struct {
    /// Current size of linear memory in bytes. Freeing allocations does not shrink it.
    memory_bytes: usize,
    /// Capacity retained by the call arena, in bytes.
    arena_bytes: usize,
    /// Number of handles tracked in the active scope.
    tracked_handles: usize,
};

pub fn stats() Stats {
    return .{
        .memory_bytes = if (is_wasm) @wasmMemorySize(0) * std.wasm.page_size else 0,
        .arena_bytes = active.memory.queryCapacity(),
        .tracked_handles = active.tracked.items.len,
    };
}

pub fn beginCall() void {
    active.frames.append(backing, .{ .first = active.tracked.items.len }) catch @panic("OOM");
}

/// Releases handles still owned by this call. Resource destructors can call
/// the host, which the canonical ABI forbids during post-return.
pub fn releaseHandles() void {
    if (active.frames.items.len != 0) calls().cancelAll();
    const first = if (active.frames.items.len > 0) active.frames.items[active.frames.items.len - 1].first else 0;
    while (active.tracked.items.len > first) {
        const item = active.tracked.pop().?;
        item.drop(@bitCast(item.handle));
    }
}

/// Resets the arena after the outermost call. For indirect results, the host
/// reads the return buffer first and invokes `cabi_post_*` to finish the call.
pub fn endCall() void {
    releaseHandles();
    _ = active.frames.pop();
    if (active.frames.items.len == 0) _ = active.memory.reset(.retain_capacity);
}

fn cabiRealloc(old: ?[*]u8, old_len: usize, alignment: usize, new_len: usize) callconv(.c) ?[*]u8 {
    const a: std.mem.Alignment = .fromByteUnits(alignment);
    const allocator = if (suspended == 0) arena() else backing;
    if (new_len == 0) return null;
    const new = allocator.rawAlloc(new_len, a, @returnAddress()) orelse @panic("OOM");
    if (old) |p| {
        const n = @min(old_len, new_len);
        @memcpy(new[0..n], p[0..n]);
        if (deliveries.fetchRemove(@intFromPtr(p))) |entry| entry.value.free();
    }
    if (suspended != 0) {
        deliveries.put(backing, @intFromPtr(new), .{ .bytes = new[0..new_len], .alignment = a }) catch @panic("OOM");
    }
    return new;
}

comptime {
    if (is_wasm) @export(&cabiRealloc, .{ .name = "cabi_realloc" });
}

const Core = enum { i32, i64, f32, f64 };

fn CoreType(comptime c: Core) type {
    return switch (c) {
        .i32 => i32,
        .i64 => i64,
        .f32 => f32,
        .f64 => f64,
    };
}

const max_flat_params = 16;

// Flattening large nested variants can exceed the default comptime branch quota.
const branch_quota = 10_000_000;

fn isHandle(comptime T: type) bool {
    return @typeInfo(T) == .@"enum" and @typeInfo(T).@"enum".mode == .nonexhaustive;
}

fn Discriminant(comptime cases: usize) type {
    if (cases <= 1 << 8) return u8;
    if (cases <= 1 << 16) return u16;
    return u32;
}

fn caseCount(comptime T: type) comptime_int {
    return switch (@typeInfo(T)) {
        .optional => 2,
        .@"union" => |u| u.field_names.len,
        .@"enum" => |e| e.field_names.len,
        else => unreachable,
    };
}

/// Returns true if a `[]const T` can cross the ABI without repacking its elements.
fn isPlain(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => |i| i.bits == 8 or i.bits == 16 or i.bits == 32 or i.bits == 64,
        .float => true,
        else => false,
    };
}

pub fn alignOf(comptime T: type) comptime_int {
    @setEvalBranchQuota(branch_quota);
    return switch (@typeInfo(T)) {
        .void => 1,
        .bool => 1,
        .int => |i| if (i.bits == 21) 4 else @divExact(i.bits, 8),
        .float => |f| @divExact(f.bits, 8),
        .pointer => 4,
        .@"enum" => if (isHandle(T)) 4 else @sizeOf(Discriminant(caseCount(T))),
        .optional => |o| @max(1, alignOf(o.child)),
        .@"union" => |u| blk: {
            var a = @sizeOf(Discriminant(u.field_names.len));
            for (u.field_types) |F| a = @max(a, alignOf(F));
            break :blk a;
        },
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed") break :blk @sizeOf(s.backing_integer.?);
            if (isBorrowed(T)) break :blk 4;
            var a = 1;
            for (s.field_types) |F| a = @max(a, alignOf(F));
            break :blk a;
        },
        else => @compileError("no canonical ABI for " ++ @typeName(T)),
    };
}

fn alignUp(comptime n: comptime_int, comptime a: comptime_int) comptime_int {
    return @divFloor(n + a - 1, a) * a;
}

pub fn sizeOf(comptime T: type) comptime_int {
    @setEvalBranchQuota(branch_quota);
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => |i| if (i.bits == 21) 4 else @divExact(i.bits, 8),
        .float => |f| @divExact(f.bits, 8),
        .pointer => 8,
        .@"enum" => if (isHandle(T)) 4 else @sizeOf(Discriminant(caseCount(T))),
        .optional => |o| alignUp(payloadOffset(T) + sizeOf(o.child), alignOf(T)),
        .@"union" => |u| blk: {
            var max = 0;
            for (u.field_types) |F| max = @max(max, sizeOf(F));
            break :blk alignUp(payloadOffset(T) + max, alignOf(T));
        },
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed") break :blk @sizeOf(s.backing_integer.?);
            if (isBorrowed(T)) break :blk 4;
            var n = 0;
            for (s.field_types) |F| n = alignUp(n, alignOf(F)) + sizeOf(F);
            break :blk alignUp(n, alignOf(T));
        },
        else => @compileError("no canonical ABI for " ++ @typeName(T)),
    };
}

fn payloadOffset(comptime T: type) comptime_int {
    @setEvalBranchQuota(branch_quota);
    const disc = @sizeOf(Discriminant(caseCount(T)));
    const payload_align = switch (@typeInfo(T)) {
        .optional => |o| alignOf(o.child),
        .@"union" => alignOf(T),
        else => unreachable,
    };
    return alignUp(disc, payload_align);
}

fn fieldOffset(comptime T: type, comptime index: usize) comptime_int {
    @setEvalBranchQuota(branch_quota);
    var n = 0;
    for (@typeInfo(T).@"struct".field_types, 0..) |F, i| {
        n = alignUp(n, alignOf(F));
        if (i == index) return n;
        n += sizeOf(F);
    }
    unreachable;
}

fn join(a: Core, b: Core) Core {
    if (a == b) return a;
    if ((a == .i32 and b == .f32) or (a == .f32 and b == .i32)) return .i32;
    return .i64;
}

fn flattenCases(comptime payloads: []const type) []const Core {
    var out: []const Core = &.{};
    for (payloads) |P| {
        const flat = flatten(P);
        var merged: []const Core = &.{};
        for (0..@max(out.len, flat.len)) |i| {
            const c = if (i >= out.len) flat[i] else if (i >= flat.len) out[i] else join(out[i], flat[i]);
            merged = merged ++ [1]Core{c};
        }
        out = merged;
    }
    return [1]Core{.i32} ++ out;
}

pub fn flatten(comptime T: type) []const Core {
    return comptime blk: {
        @setEvalBranchQuota(branch_quota);
        break :blk flattenType(T);
    };
}

fn flattenType(comptime T: type) []const Core {
    return switch (@typeInfo(T)) {
        .void => &.{},
        .bool, .@"enum" => &.{.i32},
        .int => |i| if (i.bits == 64) &.{.i64} else &.{.i32},
        .float => |f| if (f.bits == 64) &.{.f64} else &.{.f32},
        .pointer => &.{ .i32, .i32 },
        .optional => |o| flattenCases(&.{ void, o.child }),
        .@"union" => |u| blk: {
            break :blk flattenCases(u.field_types);
        },
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed" or isBorrowed(T)) break :blk &.{.i32};
            var out: []const Core = &.{};
            for (s.field_types) |F| out = out ++ flatten(F);
            break :blk out;
        },
        else => @compileError("no canonical ABI for " ++ @typeName(T)),
    };
}

// Flat values travel as raw bits in u64 slots, which makes the variant
// payload joins (f32 in an i32 slot, i32 in an i64 slot, ...) free.

fn lowerSlice(comptime T: type, items: []const T, slots: []u64) void {
    slots[1] = items.len;
    if (items.len == 0) {
        slots[0] = 0;
        return;
    }
    if (comptime isPlain(T)) {
        const data = if (lowering != null) arena().dupe(T, items) catch @panic("OOM") else items;
        slots[0] = @intFromPtr(data.ptr);
        return;
    }
    const a: std.mem.Alignment = comptime .fromByteUnits(alignOf(T));
    const buf = arena().alignedAlloc(u8, a, items.len * sizeOf(T)) catch @panic("OOM");
    for (items, 0..) |item, i| store(T, item, buf.ptr + i * sizeOf(T));
    slots[0] = @intFromPtr(buf.ptr);
}

fn liftSlice(comptime T: type, addr: u64, len: u64) []const T {
    if (len == 0) return &.{};
    const n: usize = @intCast(len);
    const delivery = deliveries.fetchRemove(@intCast(addr));
    defer if (delivery) |entry| entry.value.free();
    if (comptime isPlain(T)) {
        const ptr: [*]const T = @ptrFromInt(@as(usize, @intCast(addr)));
        if (delivery != null) return arena().dupe(T, ptr[0..n]) catch @panic("OOM");
        return ptr[0..n];
    }
    const base: [*]const u8 = @ptrFromInt(@as(usize, @intCast(addr)));
    const out = arena().alloc(T, n) catch @panic("OOM");
    for (out, 0..) |*item, i| item.* = load(T, base + i * sizeOf(T));
    return out;
}

pub fn lowerFlat(comptime T: type, value: T, slots: []u64) void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => slots[0] = @intFromBool(value),
        .int => |i| {
            if (i.bits == 64) {
                slots[0] = @bitCast(value);
            } else if (i.signedness == .signed) {
                slots[0] = @as(u32, @bitCast(@as(i32, value)));
            } else {
                slots[0] = value;
            }
        },
        .float => |f| slots[0] = if (f.bits == 64) @bitCast(value) else @as(u32, @bitCast(value)),
        .pointer => |p| lowerSlice(p.child, value, slots),
        .@"enum" => {
            if (comptime isHandle(T)) transfer(T, value);
            slots[0] = @backingInt(value);
        },
        .optional => |o| {
            @memset(slots[0..comptime flatten(T).len], 0);
            if (value) |v| {
                slots[0] = 1;
                lowerFlat(o.child, v, slots[1..]);
            }
        },
        .@"union" => |u| {
            @memset(slots[0..comptime flatten(T).len], 0);
            switch (value) {
                inline else => |v, tag| {
                    slots[0] = @backingInt(tag);
                    lowerFlat(u.field_types[@backingInt(tag)], v, slots[1..]);
                },
            }
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") {
                slots[0] = @as(s.backing_integer.?, @bitCast(value));
                return;
            }
            if (comptime isBorrowed(T)) {
                slots[0] = @backingInt(value.handle);
                return;
            }
            var at: usize = 0;
            inline for (s.field_names, s.field_types) |name, F| {
                lowerFlat(F, @field(value, name), slots[at..]);
                at += comptime flatten(F).len;
            }
        },
        else => comptime unreachable,
    }
}

pub fn liftFlat(comptime T: type, slots: []const u64) T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return slots[0] != 0,
        .int => |i| {
            if (i.bits == 64) return @bitCast(slots[0]);
            const word: u32 = @truncate(slots[0]);
            if (i.signedness == .signed) return @truncate(@as(i32, @bitCast(word)));
            return @truncate(word);
        },
        .float => |f| {
            if (f.bits == 64) return @bitCast(slots[0]);
            return @bitCast(@as(u32, @truncate(slots[0])));
        },
        .pointer => |p| return liftSlice(p.child, slots[0], slots[1]),
        .@"enum" => {
            const value: T = @fromBackingInt(@intCast(slots[0]));
            if (comptime isHandle(T)) track(T, value);
            return value;
        },
        .optional => |o| return if (slots[0] == 0) null else liftFlat(o.child, slots[1..]),
        .@"union" => |u| {
            inline for (u.field_names, u.field_types, 0..) |name, F, i| {
                if (slots[0] == i) return @unionInit(T, name, liftFlat(F, slots[1..]));
            }
            unreachable;
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return @bitCast(@as(s.backing_integer.?, @truncate(slots[0])));
            var out: T = undefined;
            var at: usize = 0;
            inline for (s.field_names, s.field_types) |name, F| {
                @field(out, name) = liftFlat(F, slots[at..]);
                at += comptime flatten(F).len;
            }
            return out;
        },
        else => comptime unreachable,
    }
}

fn put(comptime Int: type, ptr: [*]u8, value: Int) void {
    std.mem.writeInt(Int, ptr[0..@sizeOf(Int)], value, .little);
}

fn get(comptime Int: type, ptr: [*]const u8) Int {
    return std.mem.readInt(Int, ptr[0..@sizeOf(Int)], .little);
}

pub fn store(comptime T: type, value: T, ptr: [*]u8) void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => ptr[0] = @intFromBool(value),
        .int => |i| if (i.bits == 21) put(u32, ptr, value) else put(T, ptr, value),
        .float => |f| put(@Int(.unsigned, f.bits), ptr, @bitCast(value)),
        .pointer => |p| {
            var slots: [2]u64 = undefined;
            lowerSlice(p.child, value, &slots);
            put(u32, ptr, @intCast(slots[0]));
            put(u32, ptr + 4, @intCast(slots[1]));
        },
        .@"enum" => {
            if (comptime isHandle(T)) {
                transfer(T, value);
                return put(u32, ptr, @backingInt(value));
            }
            put(Discriminant(caseCount(T)), ptr, @backingInt(value));
        },
        .optional => |o| {
            ptr[0] = @intFromBool(value != null);
            if (value) |v| store(o.child, v, ptr + payloadOffset(T));
        },
        .@"union" => |u| switch (value) {
            inline else => |v, tag| {
                put(Discriminant(u.field_names.len), ptr, @backingInt(tag));
                store(u.field_types[@backingInt(tag)], v, ptr + payloadOffset(T));
            },
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return put(s.backing_integer.?, ptr, @bitCast(value));
            if (comptime isBorrowed(T)) return put(u32, ptr, @backingInt(value.handle));
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                store(F, @field(value, name), ptr + fieldOffset(T, i));
            }
        },
        else => comptime unreachable,
    }
}

pub fn load(comptime T: type, ptr: [*]const u8) T {
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return ptr[0] != 0,
        .int => |i| return if (i.bits == 21) @truncate(get(u32, ptr)) else get(T, ptr),
        .float => |f| return @bitCast(get(@Int(.unsigned, f.bits), ptr)),
        .pointer => |p| return liftSlice(p.child, get(u32, ptr), get(u32, ptr + 4)),
        .@"enum" => {
            if (comptime isHandle(T)) {
                const value: T = @fromBackingInt(@intCast(get(u32, ptr)));
                track(T, value);
                return value;
            }
            return @fromBackingInt(@intCast(get(Discriminant(caseCount(T)), ptr)));
        },
        .optional => |o| return if (ptr[0] == 0) null else load(o.child, ptr + payloadOffset(T)),
        .@"union" => |u| {
            const tag = get(Discriminant(u.field_names.len), ptr);
            inline for (u.field_names, u.field_types, 0..) |name, F, i| {
                if (tag == i) return @unionInit(T, name, load(F, ptr + payloadOffset(T)));
            }
            unreachable;
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") return @bitCast(get(s.backing_integer.?, ptr));
            var out: T = undefined;
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                @field(out, name) = load(F, ptr + fieldOffset(T, i));
            }
            return out;
        },
        else => comptime unreachable,
    }
}

fn toCore(comptime C: type, slot: u64) C {
    return switch (C) {
        i32 => @bitCast(@as(u32, @truncate(slot))),
        i64 => @bitCast(slot),
        f32 => @bitCast(@as(u32, @truncate(slot))),
        f64 => @bitCast(slot),
        else => comptime unreachable,
    };
}

fn fromCore(value: anytype) u64 {
    return switch (@TypeOf(value)) {
        i32, f32 => @as(u32, @bitCast(value)),
        i64, f64 => @bitCast(value),
        else => comptime unreachable,
    };
}

fn scratch(comptime T: type) [*]u8 {
    const a: std.mem.Alignment = comptime .fromByteUnits(alignOf(T));
    const buf = arena().alignedAlloc(u8, a, @max(sizeOf(T), 1)) catch @panic("OOM");
    return buf.ptr;
}

/// Check the signature computed from WIT against the one derived from Zig types.
fn checkSignature(comptime Func: type, comptime Args: type, comptime Ret: type) void {
    const info = @typeInfo(Func).@"fn";
    const args = flatten(Args);
    const ret = flatten(Ret);

    var expected: []const Core = if (args.len > max_flat_params) &.{.i32} else args;
    if (ret.len > 1) expected = expected ++ [1]Core{.i32};
    const expected_ret = if (ret.len == 1) CoreType(ret[0]) else void;

    var ok = info.param_types.len == expected.len and info.return_type.? == expected_ret;
    if (ok) for (info.param_types, expected) |P, e| {
        if (P.? != CoreType(e)) ok = false;
    };
    if (!ok) @compileError("raw signature " ++ @typeName(Func) ++ " does not match " ++ @typeName(Args) ++ " -> " ++ @typeName(Ret));
}

var lowering: ?*async_calls.Operation = null;

fn transfer(comptime T: type, value: T) void {
    untrack(T, value);
    if (lowering) |op| op.owned.append(arena(), .{ .handle = @backingInt(value), .drop = T.resource_drop }) catch @panic("OOM");
}

/// Starts a canonical async import. Its argument buffers stay live through STARTED.
pub fn start(func: anytype, comptime Ret: type, args: anytype) Pending(Ret) {
    const Args = @TypeOf(args);
    const n = comptime flatten(Args).len;
    const max_async_params = 4;
    const used = if (n > max_async_params) 1 else n;
    var raw: std.meta.ArgsTuple(@TypeOf(func)) = undefined;
    const pending = Pending(Ret).init(scratch(Ret));
    lowering = pending.op;
    if (n > max_async_params) {
        const buf = scratch(Args);
        store(Args, args, buf);
        raw[0] = @bitCast(@as(u32, @intFromPtr(buf)));
    } else {
        var slots: [n]u64 = undefined;
        lowerFlat(Args, args, &slots);
        inline for (0..n) |i| raw[i] = toCore(@TypeOf(raw[i]), slots[i]);
    }
    lowering = null;
    if (Ret != void) raw[used] = @bitCast(@as(u32, @intFromPtr(pending.op.out)));
    pending.op.started(@bitCast(@call(.auto, func, raw)));
    return pending;
}

/// Calls an imported function. `func` is the raw extern with the flattened signature.
pub fn call(func: anytype, comptime Ret: type, args: anytype) Ret {
    const Args = @TypeOf(args);
    const Raw = std.meta.ArgsTuple(@TypeOf(func));
    const n = comptime flatten(Args).len;
    const ret_flat = comptime flatten(Ret).len;

    var slots: [@max(n, 1)]u64 = undefined;
    var raw: Raw = undefined;
    const used = comptime if (n > max_flat_params) 1 else n;
    comptime checkSignature(@TypeOf(func), Args, Ret);
    if (n > max_flat_params) {
        const buf = scratch(Args);
        store(Args, args, buf);
        raw[0] = @bitCast(@as(u32, @intFromPtr(buf)));
    } else {
        lowerFlat(Args, args, &slots);
        inline for (0..n) |i| raw[i] = toCore(@TypeOf(raw[i]), slots[i]);
    }

    if (ret_flat > 1) {
        const out = scratch(Ret);
        raw[used] = @bitCast(@as(u32, @intFromPtr(out)));
        @call(.auto, func, raw);
        return load(Ret, out);
    }
    if (ret_flat == 0) {
        @call(.auto, func, raw);
        return liftFlat(Ret, &.{});
    }
    const slot = fromCore(@call(.auto, func, raw));
    return liftFlat(Ret, &.{slot});
}

/// Turns the raw parameters of an export back into `Args`.
pub fn liftArgs(comptime Args: type, raw: anytype) Args {
    const n = comptime flatten(Args).len;
    if (n > max_flat_params) {
        const ptr: [*]const u8 = @ptrFromInt(@as(u32, @bitCast(raw[0])));
        return load(Args, ptr);
    }
    var slots: [@max(n, 1)]u64 = undefined;
    inline for (0..n) |i| slots[i] = fromCore(raw[i]);
    return liftFlat(Args, &slots);
}

pub fn RawReturn(comptime Ret: type) type {
    const flat = flatten(Ret);
    if (flat.len == 0) return void;
    if (flat.len == 1) return CoreType(flat[0]);
    return i32;
}

/// Transfers handles in the return value to the host and releases the remaining handles.
pub fn lowerReturn(comptime Ret: type, value: Ret) RawReturn(Ret) {
    defer releaseHandles();
    const flat = comptime flatten(Ret);
    if (flat.len == 0) return;
    if (flat.len == 1) {
        var slots: [1]u64 = undefined;
        lowerFlat(Ret, value, &slots);
        return toCore(CoreType(flat[0]), slots[0]);
    }
    const out = scratch(Ret);
    store(Ret, value, out);
    return @bitCast(@as(u32, @intFromPtr(out)));
}

test "layout" {
    const Pos = struct { f64, f64, f64 };
    try std.testing.expectEqual(24, sizeOf(Pos));
    try std.testing.expectEqual(8, alignOf(Pos));

    const Rec = struct { a: u8, b: u32, c: []const u8, d: ?u16 };
    try std.testing.expectEqual(4, alignOf(Rec));
    try std.testing.expectEqual(20, sizeOf(Rec));

    const Var = union(enum) { a, b: u64, c: []const u8 };
    try std.testing.expectEqual(8, alignOf(Var));
    try std.testing.expectEqual(16, sizeOf(Var));
    try std.testing.expectEqual(2, sizeOf(?u8));
    try std.testing.expectEqual(16, sizeOf(?f64));
}

test "flatten" {
    try std.testing.expectEqualSlices(Core, &.{ .i32, .i32 }, flatten([]const u8));
    try std.testing.expectEqualSlices(Core, &.{ .i32, .f64 }, flatten(?f64));
    try std.testing.expectEqualSlices(Core, &.{ .i32, .i32 }, flatten(Result(f32, u32)));
    try std.testing.expectEqualSlices(Core, &.{ .i32, .i64, .i32 }, flatten(union(enum) { a: f64, b: []const u8, c }));
}

test "flat round trip" {
    const Rec = struct { a: i8, b: ?f32, c: Result(void, u64), d: packed struct(u8) { x: bool, y: bool, _: u6 = 0 } };
    const value: Rec = .{ .a = -3, .b = 1.5, .c = .{ .err = 1 << 40 }, .d = .{ .x = false, .y = true } };
    var slots: [flatten(Rec).len]u64 = undefined;
    lowerFlat(Rec, value, &slots);
    try std.testing.expectEqual(@as(u64, 0xffff_fffd), slots[0]);
    try std.testing.expectEqualDeep(value, liftFlat(Rec, &slots));
}

test "memory round trip" {
    const Rec = struct { a: u16, b: ?i64, c: union(enum) { x: f32, y: bool }, d: enum(u8) { p, q } };
    const value: Rec = .{ .a = 7, .b = -9, .c = .{ .y = true }, .d = .q };
    var buf: [sizeOf(Rec)]u8 align(8) = undefined;
    store(Rec, value, &buf);
    try std.testing.expectEqualDeep(value, load(Rec, &buf));
}

test "handle tracking" {
    const Res = enum(u32) {
        _,

        var dropped: [8]u32 = undefined;
        var count: usize = 0;

        pub const resource_drop = &record;

        fn record(handle: i32) callconv(.c) void {
            dropped[count] = @intCast(handle);
            count += 1;
        }
    };
    const Pair = struct { a: Res, b: ?Res };

    var slots: [flatten(Pair).len]u64 = .{ 1, 1, 2 };
    // Wasmtime requires the guest to release its local borrow slots before returning.
    beginCall();
    const borrowed = liftFlat(Borrowed(Res), &.{5});
    try std.testing.expectEqual(5, @backingInt(borrowed.handle));
    try std.testing.expectEqual(6, @backingInt(load(Borrowed(Res), &.{ 6, 0, 0, 0 }).handle));
    endCall();
    try std.testing.expectEqualSlices(u32, &.{ 6, 5 }, Res.dropped[0..Res.count]);
    Res.count = 0;

    const pair = liftFlat(Pair, &slots);
    const third = liftFlat(Res, &.{3});
    const fourth = liftFlat(Res, &.{4});
    try std.testing.expectEqual(4, active.tracked.items.len);

    // Given away, lent, kept, dropped by hand. Only `a` is left for endCall.
    lowerFlat(Res, pair.b.?, &slots);
    lowerFlat(Borrowed(Res), borrow(pair.a), &slots);
    keep(Res, third);
    drop(Res, fourth);
    try std.testing.expectEqualSlices(u32, &.{4}, Res.dropped[0..Res.count]);

    lowerReturn(void, {});
    try std.testing.expectEqualSlices(u32, &.{ 4, 1 }, Res.dropped[0..Res.count]);
    try std.testing.expectEqual(0, active.tracked.items.len);
}

test "nested exports" {
    const Res = enum(u32) {
        _,

        var dropped: [8]u32 = undefined;
        var count: usize = 0;

        pub const resource_drop = &record;

        fn record(handle: i32) callconv(.c) void {
            dropped[count] = @intCast(handle);
            count += 1;
        }
    };

    beginCall();
    const outer = liftFlat(Res, &.{1});
    const text = try arena().dupe(u8, "still here");

    beginCall();
    _ = liftFlat(Res, &.{2});
    keep(Res, outer);
    _ = liftFlat(Res, &.{3});
    lowerReturn(void, {});
    endCall();
    try std.testing.expectEqualSlices(u32, &.{ 3, 2 }, Res.dropped[0..Res.count]);
    try std.testing.expectEqualStrings("still here", text);

    _ = liftFlat(Res, &.{4});
    lowerReturn(void, {});
    endCall();
    try std.testing.expectEqualSlices(u32, &.{ 3, 2, 4 }, Res.dropped[0..Res.count]);
    try std.testing.expectEqual(0, active.frames.items.len);
}

test "a suspended task owns its arguments and adopts host buffers after another export" {
    var task: Scope = .{};
    defer task.deinit();
    const previous = activate(&task);
    beginCall();
    var source = "before".*;
    var slots: [2]u64 = undefined;
    const pending = Pending(void).init(scratch(void));
    lowering = pending.op;
    lowerFlat([]const u8, &source, &slots);
    lowering = null;
    pending.op.started(2);
    @memset(&source, 'x');

    suspendTask();
    _ = activate(previous);
    const bytes = cabiRealloc(null, 0, 1, 5).?;
    @memcpy(bytes[0..5], "after");
    beginCall();
    endCall();
    _ = activate(&task);
    resumeTask();
    defer _ = activate(previous);
    defer endCall();
    try std.testing.expectEqualStrings("before", liftFlat([]const u8, &slots));
    try std.testing.expectEqualStrings("after", liftSlice(u8, @intFromPtr(bytes), 5));
    try std.testing.expectEqual(0, deliveries.count());
    try pending.wait();
}
