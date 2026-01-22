//! Please ignore these unreachables and asserts, it's just a sample for now
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const print = std.debug.print;

const IoUring = std.os.linux.IoUring;

// TODO polish, rename, review structure, add comments, lifetime document, more log
// TODO user_data lifetime is bound with IO events, born and die quickly, and user can't control it directly; ref.data lifetime is counted by user_data, and user can increase it by Frame.hook() and keep it alive in a long transaction
// TODO define "async flow" first

/// Use @unionInit to initialize this union
pub fn UnionEnum(types: []const type) type {
    const UnionField = std.builtin.Type.UnionField;
    const EnumField = std.builtin.Type.EnumField;

    var enum_fields: [types.len]EnumField = undefined;
    for (types, 0..) |T, i| {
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

pub const Result = union(enum) {
    pub const empty: Result = .{ .ok = 0 };
    err: std.os.linux.E,
    ok: @FieldType(std.os.linux.io_uring_cqe, "res"),
    fn fromCqe(cqe: std.os.linux.io_uring_cqe) Result {
        if (cqe.err() != .SUCCESS) return .{ .err = cqe.err() };
        assert(cqe.res >= 0);
        // Negative values <= -4096 are valid results
        return .{ .ok = cqe.res };
    }
};

/// Single thread
/// TODO io_uring_prep_provide_buffers
pub fn Async(types: []const type) type {
    for (types, 0..) |T, i| {
        for (types[0..i]) |U| {
            if (T == U) {
                @compileError(std.fmt.comptimePrint("duplicated types in Async: {} and {}", .{ T, U }));
            }
            if (std.mem.eql(u8, @typeName(T), @typeName(U))) {
                @compileError(std.fmt.comptimePrint(
                    "duplicated types in Async: {} named {s} and {} named {s}",
                    .{ T, @typeName(T), U, @typeName(U) },
                ));
            }
        }
    }

    return struct {
        const A = @This();

        /// The actual data used in sqe and cqe's userdata field.
        /// If user do multiple async IO opeartions at a time, they become multiple Async,
        /// but they all point at the same Data.
        ///
        /// The question is how to create a initial one and attach it to sqe
        ///
        /// To retrieve TypedUserData from generic UserData, use inline else prongs in switch
        const UserData = blk: {
            var typed_user_data_array: [types.len]type = undefined;
            for (&typed_user_data_array, types) |*t, T| t.* = TypedUserData(T);
            break :blk UnionEnum(&typed_user_data_array);
        };

        fn TypedUserData(T: type) type {
            assert(comptime std.mem.containsAtLeastScalar(type, types, 1, T));
            return struct {
                const Typed = @This();

                /// This type only handle async opeartions' suspension and resumption
                /// - It's based on state machine, the states are marked at each IO
                /// - After the user do an aync IO, he should return next function to handle the result of this IO
                /// - User can hook multiple IO operations including timeouts
                /// - User doesn't care about Async's lifetime and memory
                const Frame = struct {
                    /// I don't allow return !void, because
                    /// 1. io_uring itself produce posix error, user can capture it in hooked next function in `Result`
                    /// 2. I will handle IoUring lib's Zig error
                    /// 3. otherwise that's user's Zig error, I must not handle it
                    pub const AsyncFunc = *const fn (data: *T, last_res: Result, frame: *Frame) void;

                    pub const noop: AsyncFunc = struct {
                        fn noop(data: *T, last_res: Result, frame: *Frame) void {
                            _ = .{ data, last_res, frame };
                        }
                    }.noop;

                    pub const State = struct {
                        next: AsyncFunc,
                    };

                    /// Put fields related to this async frame in State struct
                    state: State,
                    /// Put other fields below
                    a: *A,

                    /// This is a helper function to produce UserData with same data
                    /// TODO it'sot like a helper for now: can be merged with Async.create() and
                    /// TODO make a new function
                    ///
                    /// Points when control flow return from user to aysnc manager:
                    ///    hook(), return
                    ///
                    /// sqe.user_data is unique for in-flight IO, but since they will be refactored
                    /// to use pool/stab allocator in the future
                    pub fn hook(self: *Frame, f: AsyncFunc) *std.os.linux.io_uring_sqe {
                        const typed: *Typed = @fieldParentPtr("frame", self);
                        const sqe = while (true) {
                            if (self.a.ring.get_sqe()) |sqe| break sqe else |e| switch (e) {
                                error.SubmissionQueueFull => self.a.handle(false),
                            }
                        };

                        // TODO unreachable for simpler interface for now
                        const new_user_data = self.a.gpa.create(UserData) catch unreachable;
                        errdefer self.a.gpa.destroy(new_user_data);
                        new_user_data.* = typed.spawn(
                            .{ .a = self.a, .state = .{ .next = f } },
                        );

                        // sqe.user_data must be assigned after prep_*() functions, otherwise
                        // it will be set to 0 by IoUring lib
                        // sqe.user_data = @intFromPtr(new_user_data); // Can't do this here, sadly
                        // So I need to keep it until submission
                        self.a.addRequests(sqe, new_user_data);
                        std.log.debug(
                            "{} requested a sqe at 0x{x} with data at {*}",
                            .{ T, @intFromPtr(new_user_data), &typed.ref.data },
                        );
                        return sqe;
                    }

                    // You can call hook() at most this many times before return
                    // pub fn maxHookFanOutCount(self: Frame) u32 {
                    //     // TODO
                    // }

                    /// RefCount determintes the lifetime of data.  You could check this before return
                    /// to avoid freeing data beforehand or free at where you want
                    pub fn dataRefCount(self: *Frame) u32 {
                        const typed: *Typed = @fieldParentPtr("frame", self);
                        return typed.ref.count;
                    }
                };

                const Ref = struct {
                    data: T,
                    count: u32 = 0,
                };

                // *****************************
                // TypedUserData type definition
                // *****************************

                ref: *Ref,
                frame: Frame,

                // TODO add create() here so no need to call frame.a.create()?
                // TODO I think better not, because call a.create() shows it's not the same data

                fn init(allocator: Allocator, data: T, frame: Frame) Allocator.Error!UserData {
                    const ref = try allocator.create(Ref);
                    ref.* = .{ .data = data };
                    return attach(ref, frame);
                }

                fn deinit(self: *Typed, allocator: Allocator) void {
                    self.ref.count -= 1;
                    if (self.ref.count == 0) allocator.destroy(self.ref);
                    self.* = undefined;
                }

                fn spawn(self: Typed, frame: Frame) UserData {
                    return attach(self.ref, frame);
                }

                fn attach(ref: *Ref, frame: Frame) UserData {
                    ref.count += 1;
                    return @unionInit(UserData, @typeName(Typed), .{
                        .frame = frame,
                        .ref = ref,
                    });
                }

                /// Only call this when it's actually wrapped in a UserData
                fn toGeneric(self: *Typed) *UserData {
                    return @fieldParentPtr(@typeName(Typed), self);
                }

                fn fromGeneric(generic: *UserData) *Typed {
                    return &@field(generic, @typeName(Typed));
                }
            };
        }

        /// Users use this as one of the paramters
        pub fn TypedFrame(T: type) type {
            return TypedUserData(T).Frame;
        }

        // *********************
        // Async type definition
        // *********************

        ring: *IoUring,
        /// Used to alloc UserData, which has a maximum count, so replace it with fba later
        gpa: Allocator,

        // For populating user_data before submission, can refactor to fba later
        requests: std.ArrayListUnmanaged(struct { sqe: *std.os.linux.io_uring_sqe, user_data: u64 }) = .empty,
        count_in_queue: u32 = 0,
        yield_count: u32 = 0,

        // TODO maybe a field: max_hook_count

        pub fn init(allocator: Allocator, ring: *IoUring) A {
            // TODO FBA
            // const capacity = ring.cq.cqes.len + ring.sq.sqes.len;
            return .{ .gpa = allocator, .ring = ring };
        }

        pub fn deinit(self: *A) void {
            self.requests.deinit(self.gpa);
        }

        // TODO remove this
        fn addRequests(self: *A, sqe: *std.os.linux.io_uring_sqe, user_data: *UserData) void {
            self.requests.append(self.gpa, .{ .sqe = sqe, .user_data = @intFromPtr(user_data) }) catch unreachable;
        }

        /// This function allows you start an async control flow with another ring, gpa, and data.
        /// The user can use frame.a.create() to continue submit event in this uring, or use another
        /// Async instance.  But since UserData.ref.data is bound with a uring, you can't call
        /// hook() to create another async flow.
        pub fn create(
            self: *A,
            data: anytype,
            init_state: TypedFrame(@TypeOf(data)).State,
            init_result: Result,
        ) Allocator.Error!void {
            const T = @TypeOf(data);
            const Typed = TypedUserData(T);
            assert(comptime std.mem.containsAtLeastScalar(type, types, 1, T));

            var user_data = try Typed.init(self.gpa, data, .{
                .a = self,
                .state = init_state,
            });
            var typed = Typed.fromGeneric(&user_data);
            defer typed.deinit(self.gpa);

            std.log.debug("{} created an async control flow with data at {*}", .{ T, &typed.ref.data });

            const data_ptr = &typed.ref.data;
            const frame_ptr = &typed.frame;
            const next = frame_ptr.state.next;

            // The Frame struct given to users should always be within a UserData
            // because we retrieve UserData by Frame in hook()
            next(data_ptr, init_result, frame_ptr);
            self.submit();
        }

        fn submit(self: *A) void {
            for (self.requests.items) |req| {
                req.sqe.user_data = req.user_data;
            }
            const n = self.requests.items.len;
            self.requests.clearRetainingCapacity();
            const submit_n = self.ring.submit() catch |e| switch (e) {
                else => {
                    // TODO some errors could be resolved here
                    // TODO and others shouldn't be leaked to user either
                    std.debug.panic("unexpected error: {}", .{e});
                },
            };
            assert(n == submit_n);
            self.count_in_queue += submit_n;
            std.log.debug("submit {} request, now has {} request in-queue", .{ submit_n, self.count_in_queue });
        }

        /// Handle cqe
        pub fn handle(self: *A, wait: bool) void {
            if (self.count_in_queue == 0) std.debug.panic("no in-queue request but tried to handle()", .{});
            const n = while (true) {
                const n = self.ring.cq_ready();
                if (n != 0) break n;
                if (!wait) return;
                std.log.debug("{} request in-queue but none is ready, wait", .{self.count_in_queue});
                // TODO enter() flags could be better
                _ = self.ring.enter(0, @intFromBool(wait), std.os.linux.IORING_ENTER_GETEVENTS) catch unreachable;
                // std.Thread.sleep(5 * std.time.ns_per_s);
            };
            std.log.debug("{} cqe ready of {} in-queue request", .{ n, self.count_in_queue });
            assert(n <= self.count_in_queue);

            const cqes = self.gpa.alloc(std.os.linux.io_uring_cqe, n) catch unreachable;
            defer self.gpa.free(cqes);
            const copy_n = self.ring.copy_cqes(cqes, 0) catch unreachable;
            assert(copy_n == n);

            for (cqes) |cqe| {
                const user_data: *UserData = @ptrFromInt(cqe.user_data);
                defer self.gpa.destroy(user_data);

                // What type of Data does this UserData store?
                switch (user_data.*) {
                    inline else => |*typed| {
                        // Users can call hook() in next() to expand data's lifetime
                        defer {
                            if (typed.ref.count == 1) {
                                std.log.debug("data at {*} was destroyed", .{&typed.ref.data});
                            }
                            typed.deinit(self.gpa);
                        }
                        std.log.debug("try to handle cqe at 0x{x} with data at {*}", .{ cqe.user_data, &typed.ref.data });

                        const result = Result.fromCqe(cqe);
                        const next = typed.frame.state.next;
                        next(&typed.ref.data, result, &typed.frame);
                        self.submit();
                    },
                }
            }

            self.count_in_queue -= n;
            std.log.debug("{} cqe handled, now {} request is in-queue", .{ n, self.count_in_queue });
        }

        fn yield(self: *A) void {
            self.yield_count += 1;
            // TODO implement a adjustable yield algorithm
            // TODO or remove this function, but use wait()?
            std.Thread.yield() catch |e| switch (e) {
                std.Thread.YieldError.SystemCannotYield => std.Thread.sleep(0),
            };
        }
    };
}

test "basic IO" {
    // This test can be used as usage reference
    // pipe() / pipe2()
    // eventfd()
    // socketpair(AF_UNIX)
    // memfd_create()
    // temp files
}

test "one hook == one data ref increase and one return == one decrease " {
    // TODO expose ref count API to allow some lifetime manipulation, but be careful don't over-exposed
}

test "IO failures don't crash Async" {
    // TODO API for early quit, safely discard in-flight requests
}

test "IoUring lib errors are handled" {
    // TODO handle errors about ring itself properly
}

test "single async read completes and frees state" {
    // 1. setup ring
    // 2. create pipe
    // 3. submit async read
    // 4. write to pipe
    // 5. drive event loop
    // 6. assert:
    //    - continuation executed
    //    - ref.count == 0
}

test "tasks across rings" {
    // As I mentioned in Async.create(), you can designate tasks to another ring.
    // So, although it's single-thread designed async, it can be used in
    // one-ring-per-thread multithread environment.  Since all you need in async
    // is UserData, you can solve data race by implementing a lock-free queue of
    // UserData.
    // TODO provide some APIs to make this easier for user
}
