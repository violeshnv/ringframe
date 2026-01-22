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
    const F = Async.TypedFrame(Connect);

    gpa: Allocator,

    socket_fd: linux.fd_t,
    sock_buf: [64]u8 = undefined,

    file_fd: linux.fd_t = -1,
    file_buf: []u8 = &.{},

    fn recv(self: *Connect, res: Result, f: *F) void {
        std.log.debug("start recv()", .{});
        if (self.file_buf.len != 0) self.gpa.free(self.file_buf);

        switch (res) {
            .err => |err| {
                std.log.err("error in recv(): {t}\n", .{err});
                // Be careful of returning without hook(), that means you are
                // quiting from this async control flow.  Remember to clean "your"
                // resources if it's intended.
                return;
            },
            .ok => {},
        }

        f.hook(read).prep_recv(self.socket_fd, &self.sock_buf, 0);
    }

    fn read(self: *Connect, res: Result, f: *F) void {
        std.log.debug("start read()", .{});
        const len: usize = switch (res) {
            .err => |err| {
                std.log.err("error in read(): {t}\n", .{err});
                return;
            },
            .ok => |len| @intCast(len),
        };
        assert(len < self.sock_buf.len - 1);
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

        f.hook(send).prep_read(self.file_fd, self.file_buf, 0);
    }

    fn send(self: *Connect, res: Result, f: *F) void {
        std.log.debug("start send", .{});
        assert(self.file_fd > 0);
        f.hook(F.noop).prep_close(self.file_fd);
        self.file_fd = -1;

        const len: usize = switch (res) {
            .err => |err| {
                std.log.err("error in send(): {t}\n", .{err});
                return;
            },
            .ok => |len| @intCast(len),
        };
        assert(len == self.file_buf.len);

        f.hook(recv).prep_send(self.socket_fd, self.file_buf, 0);
    }
};

pub const CatServer = struct {
    const F = Async.TypedFrame(CatServer);

    socket_fd: linux.fd_t,
    in: linux.sockaddr.in,

    pub fn init() CatServer {
        const fd: linux.fd_t = blk: {
            const ret: isize = @bitCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0));
            assert(ret >= 0);
            break :blk @intCast(ret);
        };
        var result = CatServer{
            .socket_fd = fd,
            .in = (std.net.Ip4Address.parse("0.0.0.0", 54321) catch unreachable).sa,
        };

        {
            const ret: isize = @bitCast(linux.bind(fd, @ptrCast(&result.in), @sizeOf(@TypeOf(result.in))));
            assert(ret >= 0);
        }

        {
            const ret: isize = @bitCast(linux.listen(fd, 3));
            assert(ret >= 0);
        }

        return result;
    }

    pub fn deinit(self: *CatServer) void {
        const ret: isize = @bitCast(linux.close(self.socket_fd));
        assert(ret >= 0);
    }

    pub fn accept(self: *CatServer, res: Result, f: *F) void {
        std.log.debug("start accept", .{});
        _ = res;
        var addrlen: u32 = @sizeOf(@TypeOf(self.in));
        const sqe = f.hook(handleClient);
        sqe.prep_accept(self.socket_fd, @ptrCast(&self.in), &addrlen, 0);
        sqe.flags |= linux.IOSQE_IO_LINK;
        // Quit if haven't get any connection 5 seconds
        f.hook(F.noop).prep_link_timeout(&.{ .sec = 5, .nsec = 0 }, 0);
        // IoUring.link
    }

    // fn quit(self: *CatServer, res: Result, f: *F) void {}

    fn handleClient(self: *CatServer, res: Result, f: *F) void {
        std.log.debug("start handleClient", .{});
        const client_fd: linux.fd_t = switch (res) {
            .err => |err| {
                std.log.err("error in handleClient(): {t}\n", .{err});
                return;
            },
            .ok => |len| @intCast(len),
        };

        f.a.create(
            Connect{ .gpa = f.a.gpa, .socket_fd = client_fd },
            .{ .next = Connect.recv },
            .empty,
        ) catch unreachable;

        // handleClient() don't produce IO itself and it can hand control flow to accept()
        self.accept(.empty, f);
    }
};
