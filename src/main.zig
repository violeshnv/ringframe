const std = @import("std");
const assert = std.debug.assert;

const IoUring = std.os.linux.IoUring;

const cat = @import("cat.zig");
const Async = cat.Async;
const CatServer = cat.CatServer;

pub fn main() !void {
    var ring = try IoUring.init(32, 0);
    defer ring.deinit();

    var gpa = std.heap.GeneralPurposeAllocator(.{ .verbose_log = true }){};
    const allocator = gpa.allocator();
    defer assert(!gpa.detectLeaks());

    // It's just a test, so not path lead to CatServer.deinit()
    var a = Async.init(allocator, &ring);
    defer a.deinit();

    try a.create(
        CatServer.init(),
        .{ .next = CatServer.accept },
        .empty,
    );

    while (a.count_in_queue != 0) a.handle(true);
}
