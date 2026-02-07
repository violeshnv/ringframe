const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const linux = std.os.linux;
const IoUring = linux.IoUring;
const io_uring_cqe = linux.io_uring_cqe;
const io_uring_sqe = linux.io_uring_sqe;

/// Combine types and create a union(enum), with each field goes like `@typeName(T): T`.
pub fn UnionEnum(types: []const type) type {
    const Type = std.builtin.Type;
    const UnionField = Type.UnionField;
    const EnumField = Type.EnumField;

    var enum_fields: [types.len]EnumField = undefined;
    for (types, 0..) |T, i| {
        for (types[0..i]) |U| {
            if (T == U) {
                @compileError(std.fmt.comptimePrint(
                    "duplicated types in Async: {} and {}",
                    .{ T, U },
                ));
            }
            if (std.mem.eql(u8, @typeName(T), @typeName(U))) {
                @compileError(std.fmt.comptimePrint(
                    "duplicated types in Async: {} ({s}) and {} ({s})",
                    .{ T, @typeName(T), U, @typeName(U) },
                ));
            }
        }

        enum_fields[i] = .{
            .name = @typeName(T),
            .value = i,
        };
    }

    // enum { .@typeName(T) = iota, ... }
    const E = @Type(.{
        .@"enum" = .{
            .tag_type = std.math.IntFittingRange(0, types.len - 1),
            .fields = &enum_fields,
            .decls = &.{},
            .is_exhaustive = true,
        },
    });

    var union_fileds: [types.len]UnionField = undefined;
    for (&union_fileds, types) |*f, T| {
        f.* = .{
            .name = @typeName(T),
            .type = T,
            .alignment = @alignOf(T),
        };
    }

    // union(enum) { .@typeName(T): T = iota, ... }
    const U = @Type(.{ .@"union" = .{
        .fields = &union_fileds,
        .decls = &.{},
        .layout = .auto,
        .tag_type = E,
    } });
    return U;
}

/// Wrapper of cqe's result
pub const Result = struct {
    pub const zero: Result = .{ .result = .{ .ok = 0 }, .flags = 0 };
    result: union(enum) {
        err: linux.E,
        ok: @FieldType(io_uring_cqe, "res"),
    },
    flags: @FieldType(io_uring_cqe, "flags"),

    fn fromCqe(cqe: io_uring_cqe) Result {
        // Negative values <= -4096 are valid results
        const e = cqe.err();
        return .{
            .result = if (e != .SUCCESS) .{ .err = e } else .{ .ok = cqe.res },
            .flags = cqe.flags,
        };
    }

    pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [64]u8 = undefined;
        const bits = @typeInfo(@TypeOf(self.flags)).int.bits;
        const slice = switch (self.result) {
            .err => |e| std.fmt.bufPrint(&buf, "error={t},flags={b:0>[2]}", .{ e, self.flags, bits }),
            .ok => |k| std.fmt.bufPrint(&buf, "ok={},flags={b:0>[2]}", .{ k, self.flags, bits }),
        } catch unreachable;
        try writer.writeAll(slice);
    }
};

/// Single thread async framwork
///
/// This type only handle async opeartions' suspension and resumption
/// - It's based on state machine, the states are marked at each IO
/// - After the user do an aync IO, he should signal next function to handle the result of this IO
/// - User can hook multiple IO operations including timeouts
/// - User doesn't care about Async's lifetime and memory
///
/// Only if when no new task can be submitted unless solve some completed ones, will the Async solve
/// these completed ones immediately, otherwise a `solve` parameter is provided to signal whether to
/// solve at first and then submit new tasks.
pub fn Async(types: []const type) type {
    // Check these types' uniqueness
    _ = UnionEnum(types);

    return struct {
        const A = @This();

        pub fn Typed(T: type) type {
            comptime assert(std.mem.containsAtLeastScalar(type, types, 1, T));

            return struct {
                pub const Frame = struct {
                    /// 1. io_uring itself produce posix error, which could be captured by hooked receiver;
                    /// 2. IoUring lib's Zig errors are handled by Async framework;
                    /// 3. Otherwise that's user's Zig error.
                    pub const AsyncFunc = *const fn (data: *T, handle: *Handle, last_res: Result) void;

                    receiver: AsyncFunc,
                };

                /// All the information needed to start an async flow.
                pub const Task = struct {
                    data: T,
                    frame: Frame,
                    result: Result,
                    destructor: ?Data.Ref.Destructor = null,

                    pub fn init(data: T, init_frame: Frame, init_result: Result, destructor: ?Data.Ref.Destructor) Task {
                        return .{
                            .data = data,
                            .frame = init_frame,
                            .result = init_result,
                            .destructor = destructor,
                        };
                    }

                    pub fn installDestructor(self: *Task, destructor: Data.Ref.Destructor) void {
                        const data = Data.fromHandle(self);
                        data.ref.destructor = destructor;
                    }

                    /// Start this task on this Async.  Then call async.submit() to
                    pub fn startOnArbitraryAsync(self: Task, async: *A) Allocator.Error!void {
                        var data = try Data.init(
                            async.gpa,
                            self.data,
                            self.frame,
                            .{ .a = async },
                        );
                        defer data.deinit(async.gpa);
                        data.ref.destructor = self.destructor;
                        // The data passed to user functions must be wrapped in GenericData
                        var generic = data.toGeneric();
                        const typed = Data.fromGeneric(&generic);
                        self.frame.receiver(
                            &typed.ref.data,
                            &typed.handle,
                            self.result,
                        );
                    }
                };

                const Data = struct {
                    const Ref = struct {
                        const Destructor = *const fn (data: *T) void;
                        data: T,
                        count: u32,
                        destructor: ?Destructor = null,
                    };

                    // *****************************
                    // TypedUserData type definition
                    // *****************************

                    frame: Frame,
                    handle: Handle,
                    ref: *Ref,
                    sqe: *io_uring_sqe,

                    /// Increase reference count.
                    fn init(allocator: Allocator, data: T, frame: Frame, handle: Handle) Allocator.Error!Data {
                        const ref = try allocator.create(Ref);
                        errdefer allocator.destroy(ref);
                        ref.* = .{ .data = data, .count = 1 };
                        return .{
                            .frame = frame,
                            .handle = handle,
                            .ref = ref,
                            .sqe = undefined, // Initialized to the sqe it attachs
                        };
                    }

                    /// Decrease reference count.
                    fn deinit(self: *Data, allocator: Allocator) void {
                        self.ref.count -= 1;
                        if (self.ref.count == 0) {
                            if (self.ref.destructor) |d| d(&self.ref.data);
                            allocator.destroy(self.ref);
                        }
                        self.* = undefined;
                    }

                    /// Create io_uring userdata pointing to the same data.
                    /// Increase reference count.
                    fn spawn(self: Data) Data {
                        self.ref.count += 1;
                        return self;
                    }

                    /// This is used to create a new GenericData instead of converting
                    /// an existed one from @fieldParentPtr.
                    fn toGeneric(self: Data) GenericData {
                        return @unionInit(GenericData, @typeName(Data), self);
                    }

                    fn fromGeneric(generic: *GenericData) *Data {
                        return &@field(generic, @typeName(Data));
                    }

                    fn fromHandle(handle: *Handle) *Data {
                        return @fieldParentPtr("handle", handle);
                    }
                };

                /// Handle is a typed Async, providing typed helper functions usable during an async flow.
                pub const Handle = struct {
                    a: *A,

                    /// Useful in functions like timeout
                    pub fn nop(data: *T, handle: *Handle, last_res: Result) void {
                        _ = .{ data, handle, last_res };
                    }

                    pub fn hook(self: *Handle, receiver: Frame.AsyncFunc) (Error || SubmissionError)!*io_uring_sqe {
                        return self.hookInternal(receiver, false, false) catch |e| switch (e) {
                            CompletionError.ZeroInflight => unreachable,
                            else => return @errorCast(e),
                        };
                    }

                    /// This is a helper function to continue use the same data in next frame.
                    ///
                    /// If solve is false, CompletionError will not be return.
                    pub fn hookInternal(self: *Handle, receiver: Frame.AsyncFunc, solve: bool, wait: bool) (Error || SubmissionError || CompletionError)!*io_uring_sqe {
                        const new_generic = self.a.pool.create() catch return SubmissionError.SubmissionQueueFull;
                        errdefer self.a.pool.destroy(new_generic);

                        const sqe = try self.a.getSqe(solve, wait);

                        // Inherit data from current one
                        const data = Data.fromHandle(self);
                        var new_data = data.spawn();
                        new_data.frame = .{ .receiver = receiver };
                        new_data.sqe = sqe;

                        new_generic.* = new_data.toGeneric();
                        self.a.pending.appendAssumeCapacity(new_generic);

                        // sqe.user_data must be assigned after prep_*() functions, otherwise
                        // it will be set to 0 by IoUring lib.  Here, it is assigned so that
                        // user can save it for future use, e.g. cancelling this IO.
                        const user_data: u64 = @intFromPtr(new_generic);
                        sqe.user_data = user_data;
                        std.log.debug(
                            "Requested a sqe marked by 0x{x} with data {*}",
                            .{ user_data, &data.ref.data },
                        );
                        return sqe;
                    }

                    /// Same as Async.submit()
                    pub fn submit(self: *Handle) (Error || SubmissionError)!void {
                        self.a.submit();
                    }

                    /// How many times hook() can be called before return.
                    /// It's an O(n) function.
                    pub fn maxHookFanOutCount(self: Handle) u32 {
                        var count: u32 = 0;
                        var node = self.a.pool.free_list;
                        while (node) |next| : (node = next) count += 1;
                        return count;
                    }

                    /// RefCount determintes the lifetime of data.  You could check this before return
                    /// to avoid freeing data beforehand or free at where you want
                    pub fn dataRefCount(self: *Handle) u32 {
                        const data = Data.fromHandle(self);
                        return data.ref.count;
                    }
                };
            };
        }

        /// The actual data used in sqe and cqe's userdata field.
        ///
        /// Its lifetime is bound with IO events, born and die quickly, and user can't control it
        /// directly; ref.data lifetime is counted by user_data, and user can increase it by hook()
        /// and keep it alive in a long transaction.
        const GenericData = blk: {
            var data_types: [types.len]type = undefined;
            for (&data_types, types) |*t, T| t.* = Typed(T).Data;
            break :blk UnionEnum(&data_types);
        };

        pub const SubmissionError = error{
            /// You may call submit() or solveCompletion() to clean this error
            SubmissionQueueFull,
        };

        pub const CompletionError = error{
            /// Did you forget submit?
            ZeroInflight,
        };

        pub const Error = error{
            Unexpected,
        };

        pub const Option = struct {
            extra_hook_count: usize = 0,
        };

        const Pool = std.heap.MemoryPoolExtra(GenericData, .{ .growable = false });

        // *********************
        // Async type definition
        // *********************

        ring: *IoUring,

        /// For data in reference count
        gpa: Allocator,
        /// For data carried by sqe and cqe
        pool: Pool,
        /// For populating user_data before submission.
        /// The userdata it stores are parts of sqe queue
        pending: std.ArrayListUnmanaged(*GenericData),

        /// Tasks in sqe and cqe
        count_in_queue: u32 = 0,
        /// Tasks have been submitted to do IO
        count_inflight: u32 = 0,
        /// Call submit() to send these tasks inflight.
        count_to_submit: u32 = 0,

        pub fn init(allocator: Allocator, ring: *IoUring, comptime option: Option) Allocator.Error!A {
            // The maximum to-be-submitted tasks count
            const submission_cap = ring.sq.sqes.len + option.extra_hook_count;
            // The maximum in-queue tasks count
            const capacity = submission_cap + ring.cq.cqes.len;
            const pool = try Pool.initPreheated(allocator, capacity);
            return .{
                .ring = ring,
                .gpa = allocator,
                .pool = pool,
                .pending = try .initCapacity(allocator, submission_cap),
            };
        }

        pub fn deinit(self: *A) void {
            self.pool.deinit();
            self.pending.deinit(self.gpa);
            self.* = undefined;
        }

        /// Try to get a sqe, solve and wait using `solveCompletion()` if the parameters are set.
        /// If solve is false, CompletionError will not be return.
        /// Error is produced by ring.get_sqe() and ring.enter().
        fn getSqe(self: *A, solve: bool, wait: bool) (Error || SubmissionError || CompletionError)!*io_uring_sqe {
            errdefer {
                self.count_in_queue -= 1;
                self.count_to_submit -= 1;
            }
            defer {
                self.count_in_queue += 1;
                self.count_to_submit += 1;
            }
            return while (true) {
                break self.ring.get_sqe() catch |e| switch (e) {
                    SubmissionError.SubmissionQueueFull => if (solve) {
                        std.log.debug(
                            "Requesting a sqe but the queue is full, try to handle completed ones: {!}",
                            .{self.solveCompletion(wait)},
                        );
                        continue;
                    } else return e,
                };
            };
        }

        /// There are two phrases of submission: one is construct sqe from pending created by hook();
        /// another is call ring.submit().  This function do both, but don't guarantee submit at least
        /// one task.
        ///
        /// Error is produced by ring.enter().
        pub fn submit(self: *A) (Error || SubmissionError)!void {
            const n = self.pending.items.len;
            std.log.debug("{} inflight, {} pending, {} ready for submission", .{ self.count_inflight, n, self.count_to_submit });

            for (self.pending.items) |g| switch (g.*) {
                inline else => |*data| data.sqe.user_data = @intFromPtr(g),
            };
            self.pending.clearRetainingCapacity();

            const submit_n = self.ring.submit() catch |e| return switch (e) {
                error.CompletionQueueOvercommitted, error.SystemResources => self.solveCompletion(true) catch |err| switch (err) {
                    CompletionError.ZeroInflight => unreachable,
                    else => @errorCast(e),
                },
                // TODO handle more errors
                else => Error.Unexpected,
            };
            self.count_inflight += submit_n;
            self.count_to_submit -= submit_n;
            std.log.debug("{} submitted, {} remain, {} inflight", .{ submit_n, self.count_to_submit, self.count_inflight });
        }

        /// Error is produced by ring.enter().
        pub fn solveCompletion(self: *A, wait: bool) (Error || CompletionError)!void {
            if (self.count_inflight == 0) {
                std.log.debug("no inflight request but tried to solve", .{});
                return CompletionError.ZeroInflight;
            }
            std.log.debug("{} inflight", .{self.count_inflight});

            // Get completed tasks, wait if the parameter is set
            var n = while (true) {
                const n = self.ring.cq_ready();
                if (n != 0) break n;
                if (!wait) return;
                std.log.debug("{} inflight but none ready, so wait for it", .{self.count_inflight});
                // TODO enter() flags could be better
                const submit_n = self.ring.enter(0, 1, std.os.linux.IORING_ENTER_GETEVENTS) catch |e| switch (e) {
                    error.CompletionQueueOvercommitted => unreachable,
                    error.SystemResources => {
                        std.Thread.yield() catch std.Thread.sleep(0);
                        continue;
                    },
                    // TODO handle more errors
                    else => return Error.Unexpected,
                };
                std.log.debug("{} was submitted during waiting", .{submit_n});
            };

            // Record count of tasks inflight
            assert(n <= self.count_inflight);
            self.count_inflight -= n;
            std.log.debug("{} inflight, {} completed", .{ self.count_inflight, n });

            // Solve one by one
            while (n != 0) {
                var cqes: [64]io_uring_cqe = undefined;
                const copy_n = self.ring.copy_cqes(&cqes, 0) catch unreachable;
                assert(copy_n == @min(n, cqes.len));
                n -= copy_n;
                self.count_in_queue -= copy_n;
                for (cqes[0..copy_n]) |cqe| self.solveOneCompletion(cqe);
                std.log.debug("{} cqe solved", .{copy_n});
            }
        }

        /// Error is produced by ring.enter().
        fn solveOneCompletion(self: *A, cqe: io_uring_cqe) void {
            const data: *GenericData = @ptrFromInt(cqe.user_data);
            defer self.pool.destroy(data);

            // What type of Data does this UserData store?
            switch (data.*) {
                inline else => |*typed| {
                    // Users can call hook() in receiver() to expand data's lifetime
                    defer {
                        if (typed.ref.count == 1) std.log.debug(
                            "data {*} is about to be destroyed",
                            .{&typed.ref.data},
                        );
                        typed.deinit(self.gpa);
                    }
                    std.log.debug("try to handle cqe at 0x{x} with data {*}", .{ cqe.user_data, &typed.ref.data });

                    const result = Result.fromCqe(cqe);
                    const receiver = typed.frame.receiver;
                    receiver(&typed.ref.data, &typed.handle, result);
                },
            }
        }
    };
}

const testing = std.testing;

test "basic IO" {
    // This test can be used as usage reference
    // pipe() / pipe2()
    // eventfd()
    // socketpair(AF_UNIX)
    // memfd_create()
    // temp files
    const allocator = testing.allocator;
    const A = Async(&.{ usize, i32 });

    var ring = try IoUring.init(16, 0);

    var a = try A.init(allocator, &ring, .{});
    defer a.deinit();
}

test "one hook == one data ref increase and one solve == one decrease" {
    const T = struct {
        const A = Async(&.{@This()});

        const Task = A.Typed(@This()).Task;
        const H = A.Typed(@This()).Handle;
        observed: *std.ArrayListUnmanaged(u32),
        terminal: *bool,

        fn step(self: *@This(), h: *H, _: Result) void {
            const count = h.dataRefCount();
            self.observed.append(testing.allocator, count) catch unreachable;

            if (count >= 8) self.terminal.* = true;
            if (self.terminal.*) return;
            // Increase reference count by count + 1, 1 is to compensate one ref count decreased.
            // As a result, the ref count is doubled.
            for (0..count + 1) |i| {
                const s = h.hook(step) catch unreachable;
                assert(h.dataRefCount() == count + 1 + i);
                s.prep_nop();
            }
        }
    };

    const A = T.A;

    const allocator = testing.allocator;

    var ring = try IoUring.init(64, 0);
    defer ring.deinit();

    var a = try A.init(allocator, &ring, .{});
    defer a.deinit();

    var observed: std.ArrayListUnmanaged(u32) = .empty;
    defer observed.deinit(allocator);

    var terminal = false;

    const task = T.Task.init(
        .{ .observed = &observed, .terminal = &terminal },
        .{ .receiver = T.step },
        .zero,
        null,
    );

    try task.startOnArbitraryAsync(&a);

    while (a.count_in_queue != 0) {
        if (a.count_to_submit != 0) _ = try a.submit();
        try a.solveCompletion(true);
    }

    try testing.expectEqualSlices(
        u32,
        &.{ 1, 2, 4, 8, 7, 6, 5, 4, 3, 2, 1 },
        observed.items,
    );
}

test "IO failures don't crash Async" { // TODO
    const T = struct {
        const A = Async(&.{@This()});
        const H = A.Typed(@This()).Handle;
        called: *bool,
        fn init(self: *@This(), h: *H, r: Result) void {
            _ = .{ self, r };
            const s = h.hook(step) catch unreachable;
            var buf: [0]u8 = undefined;
            s.prep_read(-1, &buf, 0);
        }
        fn step(self: *@This(), h: *H, r: Result) void {
            _ = h;
            self.called.* = true;
            assert(std.meta.activeTag(r.result) == .err);
        }
    };

    const A = T.A;

    const allocator = testing.allocator;

    var ring = try IoUring.init(8, 0);
    defer ring.deinit();

    var a = try A.init(allocator, &ring, .{});
    defer a.deinit();

    var called = false;

    const task = A.Typed(T).Task.init(
        .{ .called = &called },
        .{ .receiver = T.init },
        .zero,
        null,
    );

    try task.startOnArbitraryAsync(&a);

    while (a.count_in_queue != 0) {
        if (a.count_to_submit != 0) _ = try a.submit();
        try a.solveCompletion(true);
    }

    try testing.expect(called);
}

test "IoUring lib errors are handled" { // TODO
}

test "single async read completes and frees state" {
    const T = struct {
        const A = Async(&.{@This()});
        const H = A.Typed(@This()).Handle;
        fd: linux.fd_t,
        buf: [32]u8 = undefined,
        fn step(self: *@This(), h: *H, r: Result) void {
            _ = r;
            const s = h.hook(read) catch unreachable;
            s.prep_read(self.fd, &self.buf, 0);
        }
        fn read(self: *@This(), h: *H, r: Result) void {
            _ = h;
            assert(r.result.ok == 5);
            assert(std.mem.eql(u8, self.buf[0..5], "hello"));
        }
    };

    const A = T.A;

    const allocator = testing.allocator;

    var ring = try IoUring.init(8, 0);
    defer ring.deinit();

    var a = try A.init(allocator, &ring, .{});
    defer a.deinit();

    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(0, linux.pipe(&fds));

    defer {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    }

    const task = A.Typed(T).Task.init(
        .{ .fd = fds[0] },
        .{ .receiver = T.step },
        .zero,
        null,
    );

    try task.startOnArbitraryAsync(&a);

    try testing.expectEqual(5, linux.write(fds[1], "hello", 5));

    while (a.count_in_queue != 0) {
        if (a.count_to_submit != 0) _ = try a.submit();
        try a.solveCompletion(true);
    }
}

test "tasks across rings" { // TODO
    // As mentioned in Task, you can designate tasks to another ring.  So, although it's single-thread
    // designed async, it can be used in one-ring-per-thread multithread environment.  Since all you
    // need in async is Task, you can solve data race by implementing a lock-free queue of Task.

    // Instead of const Connect = struct { ... };
    // Do a small scale

    // TODO local socket communication in multithread
    // const Recv = struct {
    //     const T = A.Typed(Recv);
    //     fn recv(self: *Recv, h: T.Handle, r: Result) void {}
    // };
    // const Read = struct {
    //     const T = A.Typed(Read);
    //     fn read(self: *Recv, h: T.Handle, r: Result) void {}
    // };

    // const A = Async(&.{ Recv, Read });
}
