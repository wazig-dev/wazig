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
//! running. So they always are the main thread, unless they interrupt it: the destructor of a resource that the program
//! drops itself, for example. The others are async functions without a callback. They can wait in the middle.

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

    fn save(stack_pointer: usize) Interrupted {
        return .{ .stack_pointer = stack_pointer, .tls_base = getTlsBase(), .slot_id = p3.contextGet1() };
    }

    /// Returns the stack pointer.
    fn restore(interrupted: Interrupted) usize {
        setTlsBase(interrupted.tls_base);
        p3.contextSet1(interrupted.slot_id);
        return interrupted.stack_pointer;
    }
};

/// The hook for one implementation of threads. `Thread` needs the fields that are used here, and these functions:
/// - `main` returns the main thread.
/// - `current` returns the one whose `slot_id` is in slot 1 of the context, or the main thread.
/// - `createForCall` returns a new one with thread-local variables but without a stack, or null if there is not enough
///   memory.
pub fn TaskHook(comptime Thread: type) type {
    return struct {
        /// How many calls are on the stack of the main thread. Only without other threads, there can be more than one.
        var main_calls: u32 = 0;
        /// Where the stack of the main thread starts.
        var main_stack_pointer: usize = 0;

        var main_tls_base: usize = 0;
        var main_interrupted: Interrupted = .{};

        /// A thread for calls that can't be on the main thread.
        pub const CallThread = struct {
            td: Thread,
            interrupted: Interrupted = .{},
            next_idle: ?*CallThread = null,
        };
        /// Those that no call needs now.
        var idle_threads: ?*CallThread = null;
        var stacks: p3.ShadowStackPool = .{ .max_cached = 4 };
        /// Calls can need a larger stack than other threads, because it is normally the one of the main thread.
        const max_stack_size = 1024 * 1024;

        /// The hook itself uses this stack, and so does `cabi_realloc`. Neither of them can wait.
        var hook_stack: [16 * 1024]u8 align(16) = @splat(0);
        var realloc_interrupted: Interrupted = .{};

        /// Programs that do not start threads do not need to import the functions for threads.
        var handler: *const fn (Event, usize) usize = &trackMainThread;

        /// Has to be called before the program starts the first thread.
        pub fn activate() void {
            if (handler == &switchThread) return;
            // Until now, everything has used the variables of the main thread.
            main_tls_base = getTlsBase();
            main_interrupted.tls_base = main_tls_base;

            const stack_low = @extern(?*const u8, .{ .name = "__stack_low", .linkage = .weak });
            const stack_high = @extern(?*const u8, .{ .name = "__stack_high", .linkage = .weak });
            const main_stack_size = if (stack_high) |high| @intFromPtr(high) - @intFromPtr(stack_low) else max_stack_size;
            stacks.stack_size = @max(@min(main_stack_size, max_stack_size), 16 * 1024);
            handler = &switchThread;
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
            return handler(event, stack_pointer);
        }

        /// Without other threads, every call can continue on the stack of the main thread.
        fn trackMainThread(event: Event, stack_pointer: usize) usize {
            switch (event) {
                .sync_start, .async_start, .async_resume, .initialize_start, .resource_dtor_start, .post_return_start => {
                    if (main_calls == 0) {
                        main_stack_pointer = stack_pointer;
                        main_interrupted.stack_pointer = stack_pointer;
                    }
                    main_calls += 1;
                },
                .sync_finish, .async_block, .async_finish, .initialize_finish, .resource_dtor_finish, .post_return_finish => {
                    main_calls -= 1;
                },
                .realloc_start, .realloc_finish => {},
                _ => @trap(),
            }
            return stack_pointer;
        }

        fn switchThread(event: Event, stack_pointer: usize) usize {
            switch (event) {
                .sync_start, .async_start, .async_resume, .initialize_start, .resource_dtor_start, .post_return_start => {
                    return startCall(.save(stack_pointer));
                },
                .sync_finish, .async_block, .async_finish, .initialize_finish, .resource_dtor_finish, .post_return_finish => {
                    return finishCall(stack_pointer);
                },
                .realloc_start => {
                    realloc_interrupted = .save(stack_pointer);
                    const td = Thread.current();
                    setTlsBase(if (td == Thread.main()) main_tls_base else td.tls_address);
                    return @intFromPtr(&hook_stack) + hook_stack.len;
                },
                .realloc_finish => return realloc_interrupted.restore(),
                _ => @trap(),
            }
        }

        fn startCall(interrupted: Interrupted) usize {
            if (main_calls == 0) {
                main_calls = 1;
                main_interrupted = interrupted;
                p3.contextSet1(0);
                setTlsBase(main_tls_base);
                return main_stack_pointer;
            }
            // The host can't handle errors of this function.
            const thread = idle_threads orelse Thread.createForCall() orelse @trap();
            const stack = stacks.acquire(std.heap.wasm_allocator) catch @trap();
            idle_threads = thread.next_idle;
            thread.interrupted = interrupted;
            const td = &thread.td;
            td.stack = @ptrFromInt(stack.stack_top);
            td.stack_size = stack.stack_top - stack.usableBase();
            p3.contextSet1(td.slot_id);
            setTlsBase(td.tls_address);
            return stack.stack_top;
        }

        fn finishCall(stack_pointer: usize) usize {
            const td = Thread.current();
            if (td == Thread.main()) {
                main_calls -= 1;
                // The calls that started before there were other threads are all on the same stack.
                return if (main_calls == 0) main_interrupted.restore() else stack_pointer;
            }
            const stack_top = @intFromPtr(td.stack);
            const stack_base = stack_top - td.stack_size - p3.ShadowStack.canary_size;
            stacks.release(std.heap.wasm_allocator, .{
                .memory = @as([*]align(16) u8, @ptrFromInt(stack_base))[0 .. stack_top - stack_base],
                .stack_base = stack_base,
                .stack_top = stack_top,
                .saved_sp = stack_top,
            });
            const thread: *CallThread = @alignCast(@fieldParentPtr("td", td));
            thread.next_idle = idle_threads;
            idle_threads = thread;
            return thread.interrupted.restore();
        }
    };
}

inline fn getTlsBase() usize {
    return asm volatile (if (builtin.cpu.arch == .wasm64)
            \\ .globaltype __tls_base, i64
            \\ global.get __tls_base
            \\ local.set %[ret]
        else
            \\ .globaltype __tls_base, i32
            \\ global.get __tls_base
            \\ local.set %[ret]
        : [ret] "=r" (-> usize),
    );
}

inline fn setTlsBase(address: usize) void {
    asm volatile (if (builtin.cpu.arch == .wasm64)
            \\ .globaltype __tls_base, i64
            \\ local.get %[address]
            \\ global.set __tls_base
        else
            \\ .globaltype __tls_base, i32
            \\ local.get %[address]
            \\ global.set __tls_base
        :
        : [address] "r" (address),
    );
}
