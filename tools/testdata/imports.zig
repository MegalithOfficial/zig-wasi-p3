const p3 = @import("p3");
const wit = @import("wit");

comptime {
    p3.preview1.register();
    wit.exports.increment(increment);
}

const Context = struct {
    value: u64,
    result: *u32,
};

fn increment(value: u32) u32 {
    const timer = wit.delayAsync(value);
    var result: u32 = 0;
    timer.continueWith(done, Context{ .value = wit.host.double(value), .result = &result });
    p3.drain() catch @panic("cancelled");
    return result;
}

fn done(_: void, context: Context) void {
    context.result.* = wit.addOne(@intCast(context.value));
}
