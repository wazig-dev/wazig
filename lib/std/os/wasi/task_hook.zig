//! Gives calls from the host their own stack and thread-local variables, in programs with threads on WASI Preview 3.
//!
//! The host calls exports and their callbacks in threads that the program did not start. Then `__stack_pointer` and
//! `__tls_base` still have the values of the thread that ran last. That one can be waiting, and needs its stack, or it
//! has ended and its memory is free. So the component linker adds calls of `__wasm_task_hook` around each call from the
//! host, see `src/link/Wasm/component/task_hooks.zig`.
//!
//! A call gets the stack and the identity of the main thread, as in programs without threads. If another call has not
//! returned yet and has them, it gets those of a thread that only exists for that, with its own thread-local variables.
//! wasi-libc only gives it a stack. But then, both calls are the same thread for a mutex, and it does not protect one
//! from the other.
//!
//! The host only starts synchronous functions, and async functions with a callback, when no other one of these is
//! running. So they always are the main thread, unless they interrupt it (for example, the destructor of a resource that
//! the program drops itself), or an async function without a callback is waiting there. Only those can wait in the middle.
const builtin = @import("builtin");
const std = @import("std");
const p3 = std.os.wasi.p3;

/// The parameter of `__wasm_task_hook`, with the values of `wasm-tools`.
const Event = enum(i32) {
    sync_start = 0,
    sync_finish = 1,
    async_start = 2,
    /// The host calls the callback of an async function.
    async_resume = 3,
    /// The async function or its callback returns, but the task has not ended.
    async_block = 4,
    async_finish = 5,
    initialize_start = 6,
    initialize_finish = 7,
    resource_dtor_start = 8,
    resource_dtor_finish = 9,
    post_return_start = 10,
    post_return_finish = 11,
    realloc_start = 12,
    realloc_finish = 13,
    _,
};

/// What ran before a call, and continues after it if the call has interrupted it.
const Interrupted = struct {
    stack_pointer: usize = 0,
    tls_base: usize = 0,
    slot_id: i32 = 0,
};

/// The hook for one implementation of threads. `Thread` needs the fields that are used here. `Thread.createForCall`
/// returns a new one with thread-local variables but without a stack, or null if there is not enough memory.
pub fn TaskHook(comptime Thread: type) type {
    return struct {
        /// Whether a call has the stack and the variables of the main thread.
        var main_is_busy = false;
        /// Where the stack of the main thread starts.
        var main_stack_pointer: usize = 0;
        var main_interrupted: Interrupted = .{};

        /// A thread for calls that can't be on the main thread.
        pub const CallThread = struct {
            td: Thread,
            interrupted: Interrupted = .{},
            next: ?*CallThread = null,
        };
        var active_threads: ?*CallThread = null;
        /// Those that no call needs now. They have no stack.
        var idle_threads: ?*CallThread = null;
        var stacks: p3.ShadowStackPool = .{ .max_cached = 4 };
        /// Calls can need a larger stack than other threads, because it is normally the one of the main thread.
        /// The allocator would double an allocation of exactly 1 MiB.
        const max_stack_size = 1024 * 1024 - 64;

        /// The hook itself uses this stack, and so does `cabi_realloc`. Neither of them can wait. Its end stays zero.
        var hook_stack: [64 * 1024]u8 align(16) = @splat(0);
        var realloc_stack_pointer: usize = 0;

        // Slot 1 of the context has the `slot_id` of a thread. Programs that do not start threads do not need to import
        // these functions. Without them, the address of the variables shows which thread is running.
        var get_slot: *const fn () i32 = &getNoSlot;
        var set_slot: *const fn (i32) void = &setNoSlot;

        fn getNoSlot() i32 {
            return 0;
        }

        fn setNoSlot(_: i32) void {}

        fn getContextSlot() i32 {
            return p3.contextGet1();
        }

        fn setContextSlot(slot_id: i32) void {
            p3.contextSet1(slot_id);
        }

        /// Has to be called before the program starts the first thread. Returns `p3.main_tls_base`.
        pub fn activate() callconv(.c) usize {
            // Without a call from the host, everything has used the variables of the main thread until now. Otherwise,
            // `handleEvent` has set this. It can be 0, if the program has no thread-local variables.
            if (main_stack_pointer == 0 and get_slot == &getNoSlot) p3.main_tls_base = p3.getTlsBase();
            get_slot = &getContextSlot;
            set_slot = &setContextSlot;
            return p3.main_tls_base;
        }

        /// This is `__wasm_task_hook`. There is no stack yet when it starts.
        pub fn hook(_: Event) callconv(.naked) void {
            asm volatile (switch (builtin.cpu.arch) {
                    .wasm32 =>
                    \\.globaltype __stack_pointer, i32
                    \\local.get 0
                    \\global.get __stack_pointer
                    \\local.get %[stack]
                    \\i32.const %[stack_size]
                    \\i32.add
                    \\global.set __stack_pointer
                    \\call %[handler]
                    \\global.set __stack_pointer
                    \\return
                    ,
                    .wasm64 =>
                    \\.globaltype __stack_pointer, i64
                    \\local.get 0
                    \\global.get __stack_pointer
                    \\local.get %[stack]
                    \\i64.const %[stack_size]
                    \\i64.add
                    \\global.set __stack_pointer
                    \\call %[handler]
                    \\global.set __stack_pointer
                    \\return
                    ,
                    else => unreachable,
                }
                :
                : [stack] "r" (&hook_stack),
                  [stack_size] "i" (hook_stack.len),
                  [handler] "X" (&handleEvent),
            );
        }

        /// Returns the new value of `__stack_pointer`.
        fn handleEvent(event: Event, stack_pointer: usize) callconv(.c) usize {
            if (main_stack_pointer == 0) {
                main_stack_pointer = stack_pointer;
                p3.main_tls_base = p3.getTlsBase();
            }
            switch (event) {
                .sync_start, .async_start, .async_resume, .initialize_start, .resource_dtor_start, .post_return_start => {
                    return startCall(stack_pointer);
                },
                .sync_finish, .async_block, .async_finish, .initialize_finish, .resource_dtor_finish, .post_return_finish => {
                    return finishCall();
                },
                .realloc_start => {
                    realloc_stack_pointer = stack_pointer;
                    return @intFromPtr(&hook_stack) + hook_stack.len;
                },
                .realloc_finish => {
                    if (!std.mem.allEqual(u8, hook_stack[0..16], 0)) stackOverflowInReallocForHost();
                    return realloc_stack_pointer;
                },
                _ => @trap(),
            }
        }

        fn startCall(stack_pointer: usize) usize {
            const interrupted: Interrupted = .{
                .stack_pointer = stack_pointer,
                .tls_base = p3.getTlsBase(),
                .slot_id = get_slot(),
            };
            if (!main_is_busy) {
                main_is_busy = true;
                main_interrupted = interrupted;
                set_slot(0);
                p3.setTlsBase(p3.main_tls_base);
                return main_stack_pointer;
            }
            // The host can't handle errors of this function.
            const thread = idle_threads orelse Thread.createForCall() orelse @trap();
            const stack = acquireStack() catch @trap();
            idle_threads = thread.next;
            thread.next = active_threads;
            active_threads = thread;
            thread.interrupted = interrupted;
            thread.td.stack = @ptrFromInt(stack.stack_top);
            thread.td.stack_size = stack.stack_top - stack.usableBase();
            set_slot(thread.td.slot_id);
            p3.setTlsBase(thread.td.tls_address);
            return stack.stack_top;
        }

        fn finishCall() usize {
            const interrupted = if (currentThread()) |thread| interrupted: {
                releaseStack(@intFromPtr(thread.td.stack), thread.td.stack_size);
                thread.td.stack = null;
                var link = &active_threads;
                while (link.* != thread) link = &link.*.?.next;
                link.* = thread.next;
                thread.next = idle_threads;
                idle_threads = thread;
                break :interrupted &thread.interrupted;
            } else interrupted: {
                main_is_busy = false;
                break :interrupted &main_interrupted;
            };
            set_slot(interrupted.slot_id);
            p3.setTlsBase(interrupted.tls_base);
            return interrupted.stack_pointer;
        }

        /// Returns null for the main thread, and for threads that the program has started. A call that started before
        /// `activate` does not have its slot.
        pub fn currentThread() ?*CallThread {
            const slot_id = get_slot();
            const tls_base = p3.getTlsBase();
            var next = active_threads;
            while (next) |thread| : (next = thread.next) {
                if (if (slot_id != 0) thread.td.slot_id == slot_id else thread.td.tls_address == tls_base) break;
            }
            return next;
        }

        // libc does not print messages, but the host shows the names of these functions.
        noinline fn stackOverflowInCallFromHost() noreturn {
            @panic("stack overflow in a call from the host");
        }

        noinline fn stackOverflowInReallocForHost() noreturn {
            @panic("stack overflow in cabi_realloc");
        }

        fn acquireStack() std.mem.Allocator.Error!p3.ShadowStack {
            const stack_low = @extern(?*const u8, .{ .name = "__stack_low", .linkage = .weak });
            const stack_high = @extern(?*const u8, .{ .name = "__stack_high", .linkage = .weak });
            const main_stack_size = if (stack_high) |high| @intFromPtr(high) - @intFromPtr(stack_low) else max_stack_size;
            stacks.stack_size = @max(@min(main_stack_size, max_stack_size), 16 * 1024);
            return stacks.acquire(std.heap.wasm_allocator);
        }

        fn releaseStack(stack_top: usize, stack_size: usize) void {
            const stack_base = stack_top - stack_size - p3.ShadowStack.canary_size;
            const stack: p3.ShadowStack = .{
                .memory = @as([*]align(16) u8, @ptrFromInt(stack_base))[0 .. stack_top - stack_base],
                .stack_base = stack_base,
                .stack_top = stack_top,
                .saved_sp = stack_top,
            };
            if (!stack.checkCanaryAndBounds()) stackOverflowInCallFromHost();
            stacks.release(std.heap.wasm_allocator, stack);
        }
    };
}
