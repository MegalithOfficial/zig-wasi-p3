const std = @import("std");
const p3 = @import("p3");
const wit = @import("wit");

comptime {
    p3.preview1.register();
    wit.exports.increment(increment);
}

fn increment(value: u32) u32 {
    const timer = p3.wasi.monotonic_clock.waitForAsync(std.time.ns_per_ms);
    var result = value;
    timer.continueWith(addOne, &result);
    std.debug.print("increment({d})\n", .{value});
    p3.drain() catch @panic("timer cancelled");
    return result;
}

fn addOne(_: void, result: *u32) void {
    result.* +%= 1;
}
