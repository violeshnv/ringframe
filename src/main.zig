const std = @import("std");
const assert = std.debug.assert;

const IoUring = std.os.linux.IoUring;

const cat = @import("cat.zig");
const Async = cat.Async;
const CatServer = cat.CatServer;

const Option = struct {
    port: u16,
    fn parse() !Option {
        var args = std.process.args();
        _ = args.next(); // Program name
        return .{
            .port = try std.fmt.parseUnsigned(u16, args.next() orelse "54321", 0),
        };
    }
};

pub fn main() !void {
    const option = try Option.parse();

    var ring = try IoUring.init(32, 0);
    defer ring.deinit();

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();
    defer assert(!gpa.detectLeaks());

    // It's just a test, so not path lead to CatServer.deinit()
    var a = try Async.init(allocator, &ring, .{});
    defer a.deinit();

    const task = Async.Typed(CatServer).Task.init(
        CatServer.init(allocator, option.port),
        .{ .receiver = CatServer.accept },
        .zero,
        CatServer.deinit,
    );
    try task.startOnArbitraryAsync(&a);

    try loop(&a);
}

fn loop(a: *Async) !void {
    while (a.count_in_queue != 0) {
        if (a.count_to_submit != 0) _ = try a.submit();
        try a.solveCompletion(true);
    }
}
