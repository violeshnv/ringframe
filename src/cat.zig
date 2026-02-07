//! Please ignore these unreachables and asserts, it's just a sample for now
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const print = std.debug.print;

const posix = std.posix;
const linux = std.os.linux;
const IoUring = linux.IoUring;

// If you want some dynamic, you can pass *anyopaque as a type, then you
// implemented AsyncFunc(*anyopaque) to parse anyopaque at runtime
pub const Async = @import("async.zig").Async(&.{ Connect, CatServer });
const Result = @import("async.zig").Result;

const Connect = struct {
    const H = Async.Typed(Connect).Handle;

    gpa: Allocator,

    socket_fd: linux.fd_t,
    sock_buf: [64]u8 = undefined,

    file_fd: linux.fd_t = -1,
    file_buf: []u8 = &.{},

    fn deinit(self: *Connect) void {
        // Better close file_fd and free buf
        _ = linux.close(self.socket_fd);
    }

    fn recv(self: *Connect, h: *H, r: Result) void {
        std.log.debug("start recv() with {f}", .{r});
        if (self.file_buf.len != 0) self.gpa.free(self.file_buf);

        switch (r.result) {
            .err => |err| {
                std.log.err("error in recv(): {t}\n", .{err});
                // Be careful of returning without hook(), that means you are
                // quiting from this async control flow.  Remember to clean "your"
                // resources if it's intended.
                return;
            },
            .ok => {},
        }

        {
            const s = h.hook(read) catch unreachable;
            s.prep_recv(self.socket_fd, &self.sock_buf, 0);
            s.flags |= linux.IOSQE_IO_LINK;
        }

        {
            // Quit if haven't get any data in 10 seconds
            const s = h.hook(H.nop) catch unreachable;
            s.prep_link_timeout(&.{ .sec = 10, .nsec = 0 }, 0);
        }
    }

    fn read(self: *Connect, h: *H, r: Result) void {
        std.log.debug("start read() with {f}", .{r});
        const len: usize = switch (r.result) {
            .err => |err| {
                std.log.err("error in read(): {t}\n", .{err});
                return;
            },
            .ok => |len| @intCast(len),
        };

        if (len > self.sock_buf.len - 1) {
            std.log.err("filename too long ({}): {s}\n", .{ len, self.sock_buf });
            return;
        }

        self.sock_buf[len] = 0;
        const filename = self.sock_buf[0..len :0];
        std.log.info("try to get file: {s}", .{filename});

        self.file_fd = blk: {
            const ret: isize = @bitCast(linux.open(filename, .{ .ACCMODE = .RDONLY }, 0));
            if (ret < 0) {
                std.log.err("error in open(): {t}\n", .{posix.errno(ret)});
                return;
            }
            break :blk @intCast(ret);
        };

        self.file_buf = blk: {
            var stat: linux.Stat = undefined;
            const ret = linux.fstat(self.file_fd, &stat);
            assert(ret == 0);
            assert(stat.size > 0);
            const size: usize = @intCast(stat.size);
            break :blk self.gpa.alloc(u8, size) catch unreachable;
        };
        errdefer self.gpa.free(self.file_buf);

        {
            const s = h.hook(send) catch unreachable;
            s.prep_read(self.file_fd, self.file_buf, 0);
        }
    }

    fn send(self: *Connect, h: *H, r: Result) void {
        std.log.debug("start send", .{});
        assert(self.file_fd > 0);
        {
            const s = h.hook(H.nop) catch unreachable;
            s.prep_close(self.file_fd);
        }

        self.file_fd = -1;

        const len: usize = switch (r.result) {
            .err => |err| {
                std.log.err("error in send(): {t}\n", .{err});
                self.gpa.free(self.file_buf);
                return;
            },
            .ok => |len| @intCast(len),
        };
        assert(len == self.file_buf.len);

        {
            const s = h.hook(recv) catch unreachable;
            s.prep_send(self.socket_fd, self.file_buf, 0);
        }
    }
};

pub const CatServer = struct {
    const H = Async.Typed(CatServer).Handle;

    gpa: Allocator,

    socket_fd: linux.fd_t,
    in: linux.sockaddr.in,

    pub fn deinit(self: *CatServer) void {
        _ = linux.close(self.socket_fd);
        std.log.info("cat server closed", .{});
    }

    pub fn init(allocator: Allocator, port: u16) CatServer {
        const fd: linux.fd_t = blk: {
            const ret: isize = @bitCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0));
            assert(ret >= 0);
            break :blk @intCast(ret);
        };
        var result = CatServer{
            .gpa = allocator,
            .socket_fd = fd,
            .in = (std.net.Ip4Address.parse("0.0.0.0", port) catch unreachable).sa,
        };

        {
            const ret: isize = @bitCast(linux.bind(fd, @ptrCast(&result.in), @sizeOf(@TypeOf(result.in))));
            assert(ret >= 0);
        }

        {
            const ret: isize = @bitCast(linux.listen(fd, 3));
            assert(ret >= 0);
        }

        std.log.info("listening at port {}", .{port});

        return result;
    }

    pub fn accept(self: *CatServer, h: *H, r: Result) void {
        std.log.debug("start accept() with {f}", .{r});
        var addrlen: u32 = @sizeOf(@TypeOf(self.in));

        {
            const s = h.hook(handleClient) catch unreachable;
            s.prep_accept(self.socket_fd, @ptrCast(&self.in), &addrlen, 0);
            s.flags |= linux.IOSQE_IO_LINK;
        }

        {
            // Quit if haven't get any connection in 60 seconds
            const s = h.hook(H.nop) catch unreachable;
            s.prep_link_timeout(&.{ .sec = 60, .nsec = 0 }, 0);
        }
    }

    // fn quit(self: *CatServer, res: Result, f: *F) void {}

    fn handleClient(self: *CatServer, h: *H, r: Result) void {
        std.log.debug("start handleClient() with {f}", .{r});
        const client_fd: linux.fd_t = switch (r.result) {
            .err => |err| {
                std.log.err("error in handleClient(): {t}\n", .{err});
                return;
            },
            .ok => |len| @intCast(len),
        };

        const task = Async.Typed(Connect).Task.init(
            .{ .gpa = self.gpa, .socket_fd = client_fd },
            .{ .receiver = Connect.recv },
            .zero,
            Connect.deinit,
        );
        task.startOnArbitraryAsync(h.a) catch unreachable;

        self.accept(h, .zero);
    }
};
