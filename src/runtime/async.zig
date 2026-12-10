//! Canonical ABI subtasks owned by a single guest export.
const std = @import("std");
const abi = @import("abi.zig");
const is_wasm = @import("builtin").cpu.arch == .wasm32;

extern "$root" fn @"[subtask-drop]"(handle: u32) void;
extern "$root" fn @"[subtask-cancel]"(handle: u32) u32;
extern "$root" fn @"[waitable-set-new]"() u32;
extern "$root" fn @"[waitable-set-drop]"(set: u32) void;
extern "$root" fn @"[waitable-join]"(handle: u32, set: u32) void;
extern "$root" fn @"[waitable-set-wait]"(set: u32, payload: *[2]u32) u32;
extern "$root" fn @"[waitable-set-poll]"(set: u32, payload: *[2]u32) u32;

// A blocking wait must not consume events queued for tasks.then. Lend out
// one empty set per export frame and return it only after detaching all handles.
fn borrowSet() u32 {
    if (abi.currentCalls()) |frame| {
        const idle = frame.idle_set;
        frame.idle_set = 0;
        if (idle != 0) return idle;
    }
    return @"[waitable-set-new]"();
}

fn returnSet(set: u32) void {
    // Nested exports can move the frame array while the host is waiting.
    if (abi.currentCalls()) |frame| {
        if (frame.idle_set == 0) {
            frame.idle_set = set;
            return;
        }
    }
    @"[waitable-set-drop]"(set);
}

// A timeout races the transfer in the same waitable set. Always detach both
// handles before cancelling the loser, which may already have completed.
pub fn waitEvent(handle: u32, operation: ?*Operation, timeout_ns: ?u64) ?u32 {
    const clock = @import("../bindings/wasi.zig").monotonic_clock;
    const set = borrowSet();
    defer returnSet(set);
    const timer = if (timeout_ns != null and timeout_ns.? > 0) clock.waitForAsync(timeout_ns.?) else null;
    defer if (timer) |t| t.cancel();
    if (timer) |t| {
        if (t.op.status.terminal()) return null;
        @"[waitable-join]"(t.op.handle, set);
    }
    defer if (timer) |t| @"[waitable-join]"(t.op.handle, 0);
    @"[waitable-join]"(handle, set);
    defer @"[waitable-join]"(handle, 0);
    while (true) {
        var payload: [2]u32 = undefined;
        const event = if (timeout_ns == 0) @"[waitable-set-poll]"(set, &payload) else @"[waitable-set-wait]"(set, &payload);
        if (event == 0) return null;
        if (event == event_cancel) {
            if (abi.currentCalls()) |frame| frame.host_cancelled = true;
            return null;
        }
        if (timer) |t| if (payload[0] == t.op.handle) {
            t.op.update(event, payload[0], payload[1]);
            if (t.op.status.terminal()) return null;
            continue;
        };
        if (payload[0] != handle) @panic("unexpected waitable");
        if (operation) |op| {
            op.update(event, handle, payload[1]);
            if (!op.status.terminal()) continue;
        }
        return payload[1];
    }
}

const event_subtask = 1;
const status_bits = 4;
const Status = enum(u4) {
    starting,
    started,
    returned,
    cancelled_before_start,
    cancelled_after_start,

    fn terminal(self: Status) bool {
        return self != .starting and self != .started;
    }
};

pub const Calls = struct {
    head: ?*Operation = null,
    task: bool = false,
    host_cancelled: bool = false,
    first: ?*Continuation = null,
    recycled: ?*Continuation = null,
    last: ?*Continuation = null,
    set: u32 = 0,
    idle_set: u32 = 0,
    waiting: usize = 0,
    slot: u32 = 0,
    arm: ?*const fn (u32) void = null,
    armed: bool = false,
    finishTask: ?*const fn (u32) void = null,
    cancelled: ?*const fn (u32) bool = null,

    fn stopped(self: *const Calls) bool {
        if (self.host_cancelled) return true;
        return if (self.cancelled) |check| check(self.slot) else false;
    }

    fn enqueue(self: *Calls, node: *Continuation) void {
        if (self.last) |last| last.next = node else self.first = node;
        self.last = node;
    }

    fn entry(self: *Calls, comptime Entry: type) *Entry {
        var link = &self.recycled;
        while (link.*) |node| : (link = &node.next) {
            if (node.kind == &Entry.kind) {
                link.* = node.next;
                return Entry.fromNode(node);
            }
        }
        return abi.arena().create(Entry) catch @panic("OOM");
    }

    fn attach(self: *Calls, node: *Continuation) void {
        const op = node.op;
        op.continuation = node;
        if (op.status.terminal()) return self.enqueue(node);
        if (is_wasm) {
            if (self.set == 0) self.set = @"[waitable-set-new]"();
            @"[waitable-join]"(op.handle, self.set);
        }
        self.waiting += 1;
    }

    fn notify(self: *Calls, event: u32, handle: u32, status: u32) void {
        var current = self.head;
        while (current) |op| : (current = op.next) {
            if (op.handle != handle or op.event != event) continue;
            if (op.consumed or op.continuation == null or op.status.terminal()) continue;
            op.update(event, handle, status);
            if (op.status.terminal()) {
                if (is_wasm) @"[waitable-join]"(handle, 0);
                self.waiting -= 1;
                self.enqueue(op.continuation.?);
            }
            return;
        }
        @panic("unknown subtask");
    }

    pub fn pop(self: *Calls) ?*Continuation {
        const next = self.first orelse return null;
        self.first = next.next;
        if (self.first == null) self.last = null;
        next.op.continuation = null;
        return next;
    }

    pub fn cancelAll(self: *Calls) void {
        if (is_wasm and self.idle_set != 0) {
            @"[waitable-set-drop]"(self.idle_set);
            self.idle_set = 0;
        }
        var current = self.head;
        self.head = null;
        while (current) |op| : (current = op.next) {
            if (!op.consumed) op.cancel();
        }
    }
};

pub const Operation = struct {
    next: ?*Operation,
    generation: u64 = 0,
    out: [*]u8,
    discard: *const fn ([*]u8) void,
    owned: std.ArrayList(abi.Tracked) = .empty,
    handle: u32 = 0,
    event: u32 = event_subtask,
    payload: ?[*]u8 = null,
    discard_payload: ?*const fn (u32, [*]u8) void = null,
    cancel_transfer: ?*const fn (u32) callconv(.c) u32 = null,
    status: Status = .starting,
    consumed: bool = false,
    continuation: ?*Continuation = null,

    pub fn started(self: *Operation, packed_status: u32) void {
        self.handle = packed_status >> status_bits;
        self.status = @fromBackingInt(@intCast(@as(u4, @truncate(packed_status))));
    }

    fn update(self: *Operation, event: u32, handle: u32, status: u32) void {
        if (event != self.event or self.handle != handle) @panic("unexpected waitable event");
        if (event != event_subtask) {
            if (event == @backingInt(Transfer.stream_read) or event == @backingInt(Transfer.stream_write))
                @import("stream.zig").recordStatus(handle, status);
            std.mem.writeInt(u32, self.out[0..4], status, .little);
            self.status = .returned;
            return;
        }
        self.status = @fromBackingInt(@intCast(status));
    }

    fn ready(self: *Operation, comptime block: bool) bool {
        if (self.status.terminal()) return true;
        if (!is_wasm) return false;
        return waitEvent(self.handle, self, if (block) null else 0) != null;
    }

    fn finish(self: *Operation) error{Cancelled}!void {
        self.consumed = true;
        if (is_wasm and self.event == event_subtask and self.handle != 0) @"[subtask-drop]"(self.handle);
        // Ownership transfers only when the host has started reading the arguments.
        if (self.status == .cancelled_before_start) {
            for (self.owned.items) |item| item.drop(@bitCast(item.handle));
        }
        if (self.status != .returned) return error.Cancelled;
    }

    fn interrupt(self: *Operation) void {
        if (self.cancel_transfer) |stop| {
            self.update(self.event, self.handle, stop(self.handle));
        } else if (is_wasm) self.status = @fromBackingInt(@intCast(@"[subtask-cancel]"(self.handle)));
    }

    fn cancel(self: *Operation) void {
        if (self.consumed) return;
        if (!self.status.terminal()) self.interrupt();
        self.finish() catch return;
        // A result can win the race with cancellation. Lift it to track owned resources.
        if (self.discard_payload) |discard| discard(abi.load(u32, self.out), self.payload.?) else self.discard(self.out);
    }
};

pub const Transfer = enum(u32) { stream_read = 2, stream_write = 3, future_read = 4, future_write = 5 };

/// Transfers borrow a stream or future handle. Only subtasks own a handle to drop.
pub fn transfer(kind: Transfer, handle: u32, initial: u32, cancel: *const fn (u32) callconv(.c) u32) Pending(u32) {
    // Transfers only store a u32 status. Reuse that storage across chunks
    // while older copies of Pending still observe a consumed operation.
    var current = abi.calls().head;
    const pending = while (current) |op| : (current = op.next) {
        if (!op.consumed or op.event == event_subtask) continue;
        op.* = .{ .next = op.next, .out = op.out, .discard = op.discard, .generation = op.generation + 1 };
        break Pending(u32){ .op = op, .generation = op.generation };
    } else Pending(u32).init((abi.arena().alloc(u8, 4) catch @panic("OOM")).ptr);
    pending.op.handle = handle;
    pending.op.event = @backingInt(kind);
    pending.op.cancel_transfer = cancel;
    if (initial != std.math.maxInt(u32)) pending.op.update(@backingInt(kind), handle, initial);
    return pending;
}

/// Queue validation errors through the same task queue as host completions.
pub fn deliver(comptime handler: anytype, result: anytype, data: anytype) void {
    const State = struct {
        value: @TypeOf(result),
        context: @TypeOf(data),
        fn run(_: void, state: @This()) void {
            handler(state.value, state.context);
        }
    };
    const ready = Pending(void).init(&.{});
    ready.op.status = .returned;
    ready.continueWith(State.run, State{ .value = result, .context = data });
}

/// A single-use host call scoped to the current callback.
pub fn Pending(comptime T: type) type {
    return struct {
        op: *Operation,
        generation: u64 = 0,

        const Self = @This();

        fn consumed(self: Self) bool {
            return self.generation != self.op.generation or self.op.consumed;
        }

        pub fn init(out: [*]u8) Self {
            const op = abi.arena().create(Operation) catch @panic("OOM");
            op.* = .{ .next = abi.calls().head, .out = out, .discard = discard };
            abi.calls().head = op;
            return .{ .op = op };
        }

        pub fn continueWith(self: Self, comptime handler: anytype, data: anytype) void {
            const calls = abi.calls();
            if (!calls.task) @panic("tasks.then requires a scheduled task");
            if (self.consumed() or self.op.continuation != null) @panic("host call already consumed");
            const Entry = struct {
                node: Continuation,
                data: @TypeOf(data),

                // Different context types can share machine code but require
                // different layouts. Recycle only entries of this exact type.
                var kind: u8 = 0;

                fn fromNode(node: *Continuation) *@This() {
                    return @alignCast(@fieldParentPtr("node", node));
                }

                fn run(node: *Continuation) void {
                    const item = fromNode(node);
                    const pending = Self{ .op = node.op, .generation = node.op.generation };
                    const value = pending.wait() catch return;
                    const context = item.data;
                    if (node.op.event != event_subtask) {
                        node.next = abi.calls().recycled;
                        abi.calls().recycled = node;
                    }
                    handler(value, context);
                }
            };
            const entry = calls.entry(Entry);
            entry.* = .{
                .node = .{ .op = self.op, .run = Entry.run, .kind = &Entry.kind },
                .data = data,
            };
            calls.attach(&entry.node);
        }

        fn discard(out: [*]u8) void {
            if (T != void) _ = abi.load(T, out);
        }

        /// Checks for completion without waiting or consuming the result.
        pub fn ready(self: Self) bool {
            return self.consumed() or (self.op.continuation == null and self.op.ready(false));
        }

        /// Waits for and consumes the result, preserving any WIT result type.
        pub fn wait(self: Self) error{ Cancelled, Consumed }!T {
            if (self.consumed() or self.op.continuation != null) return error.Consumed;
            if (!self.op.ready(true)) {
                self.op.cancel();
                return error.Cancelled;
            }
            try self.op.finish();
            if (T != void) return abi.load(T, self.op.out);
        }

        /// Preserve a result that wins the race with cancellation.
        pub fn waitTimeout(self: Self, timeout_ns: ?u64) error{ Cancelled, Consumed }!T {
            if (self.consumed() or self.op.continuation != null) return error.Consumed;
            if (!self.op.status.terminal() and waitEvent(self.op.handle, self.op, timeout_ns) == null)
                self.op.interrupt();
            return self.wait();
        }

        /// Cancels an outstanding call or discards its completed result.
        pub fn cancel(self: Self) void {
            if (!self.consumed() and self.op.continuation == null) self.op.cancel();
        }
    };
}

extern "$root" fn @"[context-get-0]"() u32;
extern "$root" fn @"[context-set-0]"(value: u32) void;
extern "[export]$root" fn @"[task-return]handle-task"() void;
extern "[export]$root" fn @"[task-cancel]"() void;

const event_cancel = 6;
const callback_wait = 2;
const callback_exit = 0;

const Continuation = struct {
    kind: *const u8,
    op: *Operation,
    run: *const fn (*Continuation) void,
    next: ?*Continuation = null,
};

/// Installs the callback-style canonical ABI for scheduled tasks.
/// Each suspended invocation has its own context slot.
pub fn registerTask(comptime Server: type, comptime handler: fn (u32, Server) void) void {
    const glue = struct {
        fn enter(id: u32, server: i32) callconv(.c) u32 {
            const scope = abi.heap.create(abi.Scope) catch @panic("OOM");
            scope.* = .{};
            const previous = abi.activate(scope);
            defer _ = abi.activate(previous);
            abi.beginCall();
            abi.calls().task = true;
            const srv = abi.liftArgs(struct { Server }, .{server})[0];
            handler(id, srv);
            return drive(scope, srv);
        }

        fn wake(event: u32, handle: u32, status: u32) callconv(.c) u32 {
            const scope: *abi.Scope = @ptrFromInt(@"[context-get-0]"());
            const previous = abi.activate(scope);
            defer _ = abi.activate(previous);
            abi.resumeTask();
            if (event >= event_subtask and event < event_cancel) abi.calls().notify(event, handle, status);
            if (event == event_cancel) abi.calls().host_cancelled = true;
            return drive(scope, null);
        }

        fn drive(scope: *abi.Scope, initial: ?Server) u32 {
            // A continuation can register more work or re-enter the plugin.
            while (!abi.calls().stopped()) {
                const next = abi.calls().pop() orelse break;
                next.run(next);
            }
            const calls = abi.calls();
            if (!calls.stopped() and calls.waiting > @as(usize, @intFromBool(calls.armed))) {
                if (!calls.armed) {
                    if (calls.arm) |arm| {
                        arm(calls.slot);
                        abi.calls().armed = true;
                    }
                }
                // The host admits one root call at a time. Release it before
                // waiting so another export can cancel this invocation.
                if (initial) |srv| {
                    srv.deinit();
                    @"[task-return]handle-task"();
                }
                abi.suspendTask();
                @"[context-set-0]"(@intFromPtr(scope));
                return (abi.calls().set << status_bits) | callback_wait;
            }
            if (calls.set != 0) {
                var current = calls.head;
                while (current) |op| : (current = op.next) {
                    if (op.continuation != null and !op.status.terminal()) @"[waitable-join]"(op.handle, 0);
                }
                @"[waitable-set-drop]"(calls.set);
            }
            const cancelled = calls.host_cancelled;
            if (calls.finishTask) |finish| finish(calls.slot);
            abi.endCall();
            scope.deinit();
            abi.heap.destroy(scope);
            if (initial != null) {
                if (cancelled) @"[task-cancel]"() else @"[task-return]handle-task"();
            }
            return callback_exit;
        }
    };
    @export(&glue.enter, .{ .name = "[async-lift]handle-task" });
    @export(&glue.wake, .{ .name = "[callback][async-lift]handle-task" });
}

test "subtask status and consumption are shared by pending copies" {
    abi.beginCall();
    defer abi.endCall();
    var result = [_]u8{ 0x34, 0x12 };
    const call = Pending(u16).init(&result);
    const copy = call;
    call.op.started(0x71);
    try std.testing.expect(!call.ready());
    call.op.update(event_subtask, 7, 2);
    try std.testing.expect(copy.ready());
    try std.testing.expectEqual(0x1234, try copy.wait());
    try std.testing.expectError(error.Consumed, call.wait());
}

test "cancellation reclaims only untransferred inputs and unclaimed outputs" {
    const Resource = enum(u32) {
        _,
        var dropped: u32 = 0;
        pub const resource_drop = &record;

        fn record(id: i32) callconv(.c) void {
            dropped += @intCast(id);
        }
    };
    abi.beginCall();
    var result = [_]u8{ 8, 0, 0, 0 };
    const before = Pending(void).init(&result);
    const after = Pending(void).init(&result);
    try before.op.owned.append(abi.arena(), .{ .handle = 1, .drop = Resource.resource_drop });
    try after.op.owned.append(abi.arena(), .{ .handle = 2, .drop = Resource.resource_drop });
    before.op.started(3);
    after.op.started(4);
    try std.testing.expectError(error.Cancelled, before.wait());
    after.cancel();
    after.cancel();
    try std.testing.expectEqual(1, Resource.dropped);

    const completed = Pending(Resource).init(&result);
    completed.op.started(2);
    abi.endCall();
    try std.testing.expectEqual(9, Resource.dropped);
}

test "a slow subtask does not delay another continuation" {
    const Handler = struct {
        fn record(value: u8, output: *u8) void {
            output.* = value;
        }
    };
    abi.beginCall();
    defer abi.endCall();
    const calls = abi.calls();
    calls.task = true;
    var output: u8 = 0;
    var one = [_]u8{1};
    var two = [_]u8{2};
    const slow = Pending(u8).init(&one);
    const fast = Pending(u8).init(&two);
    slow.op.started(0x10);
    fast.op.started(0x21);
    slow.continueWith(Handler.record, &output);
    fast.continueWith(Handler.record, &output);
    try std.testing.expectError(error.Consumed, slow.wait());
    calls.notify(event_subtask, 1, 1);
    try std.testing.expect(calls.pop() == null);
    calls.notify(event_subtask, 2, 2);
    const first = calls.pop().?;
    first.run(first);
    try std.testing.expectEqual(2, output);
    calls.notify(event_subtask, 1, 2);
    const last = calls.pop().?;
    last.run(last);
    try std.testing.expectEqual(1, output);
    try std.testing.expectEqual(0, calls.waiting);
    try std.testing.expect(calls.pop() == null);
}

test "a cancelled transfer releases its pending read without dropping the stream as a subtask" {
    const Stop = struct {
        var handle: u32 = 0;
        fn stop(id: u32) callconv(.c) u32 {
            handle = id;
            return 2;
        }
    };
    abi.beginCall();
    const pending = transfer(.stream_read, 17, std.math.maxInt(u32), Stop.stop);
    pending.cancel();
    try std.testing.expectEqual(17, Stop.handle);
    try std.testing.expectError(error.Consumed, pending.wait());
    abi.endCall();
}

test "a stream continuation can finish while a future is pending" {
    const Handler = struct {
        fn record(value: u32, out: *u32) void {
            out.* = value;
        }
        fn stop(_: u32) callconv(.c) u32 {
            return 2;
        }
    };
    abi.beginCall();
    defer abi.endCall();
    const calls = abi.calls();
    calls.task = true;
    var out: u32 = 0;
    const blocked = std.math.maxInt(u32);
    transfer(.future_read, 1, blocked, Handler.stop).continueWith(Handler.record, &out);
    transfer(.stream_read, 2, blocked, Handler.stop).continueWith(Handler.record, &out);
    calls.notify(2, 2, 64);
    const node = calls.pop().?;
    node.run(node);
    try std.testing.expectEqual(64, out);
    try std.testing.expectEqual(1, calls.waiting);
    try std.testing.expect(calls.pop() == null);
}

test "a fragmented transfer reuses storage without reviving a consumed copy" {
    const Test = struct {
        fn consume(n: u32, count: *usize) void {
            count.* += n >> status_bits;
        }

        fn stop(_: u32) callconv(.c) u32 {
            return 2;
        }
    };
    abi.beginCall();
    defer abi.endCall();
    const calls = abi.calls();
    calls.task = true;
    var bytes: usize = 0;
    const first = transfer(.stream_read, 9, 16, Test.stop);
    first.continueWith(Test.consume, &bytes);
    const entry = calls.pop().?;
    entry.run(entry);
    const baseline = abi.stats().arena_bytes;
    for (1..4096) |_| {
        const next = transfer(.stream_read, 9, std.math.maxInt(u32), Test.stop);
        try std.testing.expectError(error.Consumed, first.wait());
        first.cancel();
        next.continueWith(Test.consume, &bytes);
        calls.notify(@backingInt(Transfer.stream_read), 9, 16);
        const node = calls.pop().?;
        node.run(node);
    }
    try std.testing.expectEqual(4096, bytes);
    try std.testing.expectEqual(baseline, abi.stats().arena_bytes);
}

test "validation errors wait for the task to drain its queue" {
    const Test = struct {
        fn failed(result: error{InvalidPath}!void, called: *bool) void {
            result catch {
                called.* = true;
            };
        }
    };
    abi.beginCall();
    defer abi.endCall();
    abi.calls().task = true;
    var called = false;
    deliver(Test.failed, @as(error{InvalidPath}!void, error.InvalidPath), &called);
    try std.testing.expect(!called);
    const node = abi.calls().pop().?;
    node.run(node);
    try std.testing.expect(called);
}

test "recycled continuations preserve over-aligned context" {
    const Context = struct {
        nested: struct { value: u128 },
        output: *u128,

        fn record(n: u32, ctx: @This()) void {
            ctx.output.* = ctx.nested.value + n;
        }

        fn stop(_: u32) callconv(.c) u32 {
            return 2;
        }
    };
    abi.beginCall();
    defer abi.endCall();
    abi.calls().task = true;
    var output: u128 = 0;
    for (0..2) |i| {
        const value = (@as(u128, 1) << 100) + i;
        const pending = transfer(.stream_read, 1, 16, Context.stop);
        pending.continueWith(Context.record, Context{ .nested = .{ .value = value }, .output = &output });
        const node = abi.calls().pop().?;
        node.run(node);
        try std.testing.expectEqual(value + 16, output);
    }
}
