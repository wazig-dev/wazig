//! WASI Preview 3 (0.3.0) Canonical ABI imports and Preview 1 compatibility wrappers.

const builtin = @import("builtin");
const std = @import("std");
const wasi = std.os.wasi;

// ============================================================================
// P3 Async Canonical Built-in Imports & Wire Constants
// ============================================================================

pub const BLOCKED: u32 = 0xffff_ffff;

pub const SubtaskState = enum(u4) {
    starting = 0,
    started = 1,
    returned = 2,
    _,
};

pub const ReturnStatus = enum(u4) {
    completed = 0,
    dropped = 1,
    cancelled = 2,
    _,
};

pub const EventCode = enum(i32) {
    none = 0,
    subtask = 1,
    stream_read = 2,
    stream_write = 3,
    future_read = 4,
    future_write = 5,
    _,
};

pub const waitable_set = struct {
    pub extern "[waitable-set]" fn new() i32;
    pub extern "[waitable-set]" fn wait(set: i32, payload_ptr: *[2]i32) i32;
    pub extern "[waitable-set]" fn poll(set: i32, payload_ptr: *[2]i32) i32;
    pub extern "[waitable-set]" fn drop(set: i32) void;
};

pub const waitable = struct {
    pub extern "[waitable]" fn join(waitable: i32, set: i32) void;
};

pub const subtask = struct {
    pub extern "[subtask]" fn drop(subtask: i32) void;
    pub extern "[subtask]" fn cancel(subtask: i32) i32;
};

pub const yield_builtin = struct {
    pub extern "[yield]" fn yield() i32;
};

/// Component Model cooperative threading (`🧵`, WASI 0.3.3) canonical built-ins.
/// Only imported into the final Wasm module when actually referenced by reachable code.
pub const thread_builtin = struct {
    pub extern "[thread]" fn index() i32;
    pub extern "[thread]" fn @"new-indirect"(func_idx: usize, arg: usize) i32;
    pub extern "[thread]" fn @"resume-later"(tid: i32) void;
    pub extern "[thread]" fn @"suspend"() i32;
    pub extern "[thread]" fn @"suspend-then-resume"(tid: i32) i32;
    pub extern "[thread]" fn @"yield-then-resume"(tid: i32) i32;
    pub extern "[thread]" fn @"suspend-then-promote"(tid: i32) i32;
    pub extern "[thread]" fn @"yield-then-promote"(tid: i32) i32;
};

/// Component Model per-thread context slots (always `i32` for Wasmtime 51+ compatibility
/// on both `wasm32` and `wasm64`). Slot 0 is gated by `component-model-async`; slot 1
/// is gated by `component-model-threading`.
pub const context_builtin = struct {
    pub extern "[context]" fn @"get-i32-0"() i32;
    pub extern "[context]" fn @"set-i32-0"(val: i32) void;
    pub extern "[context]" fn @"get-i32-1"() i32;
    pub extern "[context]" fn @"set-i32-1"(val: i32) void;
};

pub const future_u8 = struct {
    pub extern "[future]future<u8>" fn new() u64;
    pub extern "[future]future<u8>" fn @"read-async"(future: i32, ptr: *u8) u32;
    pub extern "[future]future<u8>" fn @"write-async"(future: i32, ptr: *const u8) u32;
    pub extern "[future]future<u8>" fn @"cancel-read"(future: i32) u32;
    pub extern "[future]future<u8>" fn @"drop-readable"(future: i32) void;
    pub extern "[future]future<u8>" fn @"drop-writable"(future: i32) void;
};

pub const stream_u8 = struct {
    pub extern "[stream]stream<u8>" fn new() u64;
    pub extern "[stream]stream<u8>" fn @"read-async"(readable: i32, ptr: [*]u8, len: usize) usize;
    pub extern "[stream]stream<u8>" fn @"write-async"(writable: i32, ptr: [*]const u8, len: usize) usize;
    pub extern "[stream]stream<u8>" fn @"cancel-read"(readable: i32) u32;
    pub extern "[stream]stream<u8>" fn @"cancel-write"(writable: i32) u32;
    pub extern "[stream]stream<u8>" fn @"drop-readable"(readable: i32) void;
    pub extern "[stream]stream<u8>" fn @"drop-writable"(writable: i32) void;
};

pub const stream_dir_entry = struct {
    pub extern "[stream]wasi:filesystem/types@0.3.0#[method]descriptor.read-directory#0" fn @"read-async"(readable: i32, ptr: [*]CanonDirectoryEntry, len: usize) usize;
    pub extern "[stream]wasi:filesystem/types@0.3.0#[method]descriptor.read-directory#0" fn @"drop-readable"(readable: i32) void;
};

pub const stream_tcp_socket = struct {
    pub extern "[stream]wasi:sockets/types@0.3.0#[method]tcp-socket.listen#0" fn @"read-async"(readable: i32, ptr: [*]i32, len: usize) usize;
    pub extern "[stream]wasi:sockets/types@0.3.0#[method]tcp-socket.listen#0" fn @"cancel-read"(readable: i32) u32;
    pub extern "[stream]wasi:sockets/types@0.3.0#[method]tcp-socket.listen#0" fn @"drop-readable"(readable: i32) void;
};

pub const future_tcp_send = struct {
    pub extern "[future]wasi:sockets/types@0.3.0#[method]tcp-socket.send#1" fn @"read-async"(future: i32, ptr: *[20]u8) u32;
    pub extern "[future]wasi:sockets/types@0.3.0#[method]tcp-socket.send#1" fn @"cancel-read"(future: i32) u32;
    pub extern "[future]wasi:sockets/types@0.3.0#[method]tcp-socket.send#1" fn @"drop-readable"(future: i32) void;
};

pub const future_tcp_recv = struct {
    pub extern "[future]wasi:sockets/types@0.3.0#[method]tcp-socket.receive#1" fn @"read-async"(future: i32, ptr: *[20]u8) u32;
    pub extern "[future]wasi:sockets/types@0.3.0#[method]tcp-socket.receive#1" fn @"cancel-read"(future: i32) u32;
    pub extern "[future]wasi:sockets/types@0.3.0#[method]tcp-socket.receive#1" fn @"drop-readable"(future: i32) void;
};

pub const future_stdin = struct {
    pub extern "[future]wasi:cli/stdin@0.3.0#read-via-stream#1" fn @"read-async"(future: i32, ptr: *[2]u8) u32;
    pub extern "[future]wasi:cli/stdin@0.3.0#read-via-stream#1" fn @"drop-readable"(future: i32) void;
};

pub const future_stdout = struct {
    pub extern "[future]wasi:cli/stdout@0.3.0#write-via-stream#1" fn @"read-async"(future: i32, ptr: *[2]u8) u32;
    pub extern "[future]wasi:cli/stdout@0.3.0#write-via-stream#1" fn @"cancel-read"(future: i32) u32;
    pub extern "[future]wasi:cli/stdout@0.3.0#write-via-stream#1" fn @"drop-readable"(future: i32) void;
};

pub const future_stderr = struct {
    pub extern "[future]wasi:cli/stderr@0.3.0#write-via-stream#1" fn @"read-async"(future: i32, ptr: *[2]u8) u32;
    pub extern "[future]wasi:cli/stderr@0.3.0#write-via-stream#1" fn @"cancel-read"(future: i32) u32;
    pub extern "[future]wasi:cli/stderr@0.3.0#write-via-stream#1" fn @"drop-readable"(future: i32) void;
};

pub const future_fs_read = struct {
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.read-via-stream#1" fn @"read-async"(future: i32, ptr: *[20]u8) u32;
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.read-via-stream#1" fn @"drop-readable"(future: i32) void;
};

pub const future_fs_write = struct {
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.write-via-stream#1" fn @"read-async"(future: i32, ptr: *[20]u8) u32;
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.write-via-stream#1" fn @"drop-readable"(future: i32) void;
};

pub const future_fs_append = struct {
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.append-via-stream#1" fn @"read-async"(future: i32, ptr: *[20]u8) u32;
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.append-via-stream#1" fn @"drop-readable"(future: i32) void;
};

pub const future_fs_readdir = struct {
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.read-directory#1" fn @"read-async"(future: i32, ptr: *[20]u8) u32;
    pub extern "[future]wasi:filesystem/types@0.3.0#[method]descriptor.read-directory#1" fn @"drop-readable"(future: i32) void;
};

// ============================================================================
// Canonical ABI 0.3.0 Extern Declarations
// ============================================================================

// As for wit-bindgen, `[async-lower]` is for asynchronous calls. Code of other modules can import the same
// function for synchronous calls by its plain name, and LLVM has only one function for both if the name is
// the same.

// wasi:cli/exit@0.3.0
pub extern "wasi:cli/exit@0.3.0" fn exit(status: i32) noreturn;
pub extern "wasi:cli/exit@0.3.0" fn @"exit-with-code"(status_code: i32) noreturn;

// wasi:cli/environment@0.3.0
pub extern "wasi:cli/environment@0.3.0" fn @"get-arguments"(ret_area: *anyopaque) void;
pub extern "wasi:cli/environment@0.3.0" fn @"get-environment"(ret_area: *anyopaque) void;
pub extern "wasi:cli/environment@0.3.0" fn @"get-initial-cwd"(ret_area: *anyopaque) void;

// wasi:cli/stdin@0.3.0, wasi:cli/stdout@0.3.0, wasi:cli/stderr@0.3.0
pub const stdin_mod = struct {
    pub extern "wasi:cli/stdin@0.3.0" fn @"read-via-stream"(ret_area: *[2]i32) void;
};
pub const stdout_mod = struct {
    pub extern "wasi:cli/stdout@0.3.0" fn @"write-via-stream"(data: i32) i32;
};
pub const stderr_mod = struct {
    pub extern "wasi:cli/stderr@0.3.0" fn @"write-via-stream"(data: i32) i32;
};

// wasi:cli/terminal-*@0.3.0
pub const terminal = struct {
    pub extern "wasi:cli/terminal-stdin@0.3.0" fn @"get-terminal-stdin"(ret_area: *[2]i32) void;
    pub extern "wasi:cli/terminal-stdout@0.3.0" fn @"get-terminal-stdout"(ret_area: *[2]i32) void;
    pub extern "wasi:cli/terminal-stderr@0.3.0" fn @"get-terminal-stderr"(ret_area: *[2]i32) void;
    pub extern "wasi:cli/terminal-input@0.3.0" fn @"[resource-drop]terminal-input"(handle: i32) void;
    pub extern "wasi:cli/terminal-output@0.3.0" fn @"[resource-drop]terminal-output"(handle: i32) void;
};

// wasi:clocks/monotonic-clock@0.3.0
pub const monotonic_clock = struct {
    pub extern "wasi:clocks/monotonic-clock@0.3.0" fn now() u64;
    pub extern "wasi:clocks/monotonic-clock@0.3.0" fn @"get-resolution"() u64;
    pub extern "wasi:clocks/monotonic-clock@0.3.0" fn @"[async-lower]wait-until"(when: u64) i32;
    pub extern "wasi:clocks/monotonic-clock@0.3.0" fn @"[async-lower]wait-for"(how_long: u64) i32;
    pub const @"wait-until" = @"[async-lower]wait-until";
    pub const @"wait-for" = @"[async-lower]wait-for";
};
pub const @"wait-until" = monotonic_clock.@"wait-until";
pub const @"wait-for" = monotonic_clock.@"wait-for";

// wasi:clocks/system-clock@0.3.0
pub const system_clock = struct {
    pub extern "wasi:clocks/system-clock@0.3.0" fn now(ret_area: *anyopaque) void;
    pub extern "wasi:clocks/system-clock@0.3.0" fn @"get-resolution"() u64;
};

// wasi:random/random@0.3.0
pub extern "wasi:random/random@0.3.0" fn @"get-random-bytes"(max_len: u64, ret_area: *anyopaque) void;
pub extern "wasi:random/random@0.3.0" fn @"get-random-u64"() u64;

// wasi:filesystem/preopens@0.3.0
pub extern "wasi:filesystem/preopens@0.3.0" fn @"get-directories"(ret_area: *anyopaque) void;

// wasi:filesystem/types@0.3.0 — sync stream methods & resource drop
pub extern "wasi:filesystem/types@0.3.0" fn @"[method]descriptor.read-via-stream"(self: i32, offset: u64, ret_area: *[2]i32) void;
pub extern "wasi:filesystem/types@0.3.0" fn @"[method]descriptor.write-via-stream"(self: i32, data: i32, offset: u64) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[method]descriptor.append-via-stream"(self: i32, data: i32) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[method]descriptor.read-directory"(self: i32, ret_area: *[2]i32) void;
pub extern "wasi:filesystem/types@0.3.0" fn @"[resource-drop]descriptor"(handle: i32) void;

// wasi:filesystem/types@0.3.0 — async methods with <= 4 flat params
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.advise"(self: i32, offset: u64, length: u64, advice: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.sync-data"(self: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.get-flags"(self: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.get-type"(self: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.set-size"(self: i32, size: u64, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.sync"(self: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.create-directory-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.stat"(self: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.stat-at"(self: i32, path_flags: u32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.readlink-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.remove-directory-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.unlink-file-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.is-same-object"(self: i32, other: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.metadata-hash"(self: i32, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.metadata-hash-at"(self: i32, path_flags: u32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) i32;

// wasi:filesystem/types@0.3.0 — async methods with > 4 flat params (params spilled to pointer)
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.set-times"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.set-times-at"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.link-at"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.open-at"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.rename-at"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
pub extern "wasi:filesystem/types@0.3.0" fn @"[async-lower][method]descriptor.symlink-at"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;

pub const @"[method]descriptor.advise" = @"[async-lower][method]descriptor.advise";
pub const @"[method]descriptor.sync-data" = @"[async-lower][method]descriptor.sync-data";
pub const @"[method]descriptor.get-flags" = @"[async-lower][method]descriptor.get-flags";
pub const @"[method]descriptor.get-type" = @"[async-lower][method]descriptor.get-type";
pub const @"[method]descriptor.set-size" = @"[async-lower][method]descriptor.set-size";
pub const @"[method]descriptor.sync" = @"[async-lower][method]descriptor.sync";
pub const @"[method]descriptor.create-directory-at" = @"[async-lower][method]descriptor.create-directory-at";
pub const @"[method]descriptor.stat" = @"[async-lower][method]descriptor.stat";
pub const @"[method]descriptor.stat-at" = @"[async-lower][method]descriptor.stat-at";
pub const @"[method]descriptor.readlink-at" = @"[async-lower][method]descriptor.readlink-at";
pub const @"[method]descriptor.remove-directory-at" = @"[async-lower][method]descriptor.remove-directory-at";
pub const @"[method]descriptor.unlink-file-at" = @"[async-lower][method]descriptor.unlink-file-at";
pub const @"[method]descriptor.is-same-object" = @"[async-lower][method]descriptor.is-same-object";
pub const @"[method]descriptor.metadata-hash" = @"[async-lower][method]descriptor.metadata-hash";
pub const @"[method]descriptor.metadata-hash-at" = @"[async-lower][method]descriptor.metadata-hash-at";
pub const @"[method]descriptor.set-times" = @"[async-lower][method]descriptor.set-times";
pub const @"[method]descriptor.set-times-at" = @"[async-lower][method]descriptor.set-times-at";
pub const @"[method]descriptor.link-at" = @"[async-lower][method]descriptor.link-at";
pub const @"[method]descriptor.open-at" = @"[async-lower][method]descriptor.open-at";
pub const @"[method]descriptor.rename-at" = @"[async-lower][method]descriptor.rename-at";
pub const @"[method]descriptor.symlink-at" = @"[async-lower][method]descriptor.symlink-at";

// wasi:sockets/types@0.3.0 — only emitted into the final Wasm module when socket APIs are reachable
pub const sockets_types = struct {
    // tcp-socket
    pub extern "wasi:sockets/types@0.3.0" fn @"[static]tcp-socket.create"(address_family: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.bind"(
        self: i32,
        tag: i32,
        p0: i32,
        p1: i32,
        p2: i32,
        p3: i32,
        p4: i32,
        p5: i32,
        p6: i32,
        p7: i32,
        p8: i32,
        p9: i32,
        p10: i32,
        ret_area: *anyopaque,
    ) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[async-lower][method]tcp-socket.connect"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.listen"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.send"(self: i32, data: i32) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.receive"(self: i32, ret_area: *[2]i32) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-local-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-remote-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-is-listening"(self: i32) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-address-family"(self: i32) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-listen-backlog-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-keep-alive-enabled"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-keep-alive-enabled"(self: i32, value: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-keep-alive-idle-time"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-keep-alive-idle-time"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-keep-alive-interval"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-keep-alive-interval"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-keep-alive-count"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-keep-alive-count"(self: i32, value: u32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-hop-limit"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-hop-limit"(self: i32, value: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-receive-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-receive-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.get-send-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]tcp-socket.set-send-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[resource-drop]tcp-socket"(handle: i32) void;

    pub const @"[method]tcp-socket.connect" = @"[async-lower][method]tcp-socket.connect";

    // udp-socket
    pub extern "wasi:sockets/types@0.3.0" fn @"[static]udp-socket.create"(address_family: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.bind"(
        self: i32,
        tag: i32,
        p0: i32,
        p1: i32,
        p2: i32,
        p3: i32,
        p4: i32,
        p5: i32,
        p6: i32,
        p7: i32,
        p8: i32,
        p9: i32,
        p10: i32,
        ret_area: *anyopaque,
    ) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.connect"(
        self: i32,
        tag: i32,
        p0: i32,
        p1: i32,
        p2: i32,
        p3: i32,
        p4: i32,
        p5: i32,
        p6: i32,
        p7: i32,
        p8: i32,
        p9: i32,
        p10: i32,
        ret_area: *anyopaque,
    ) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.disconnect"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[async-lower][method]udp-socket.send"(params_ptr: *const anyopaque, ret_area: *anyopaque) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[async-lower][method]udp-socket.receive"(self: i32, ret_area: *anyopaque) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.get-local-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.get-remote-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.get-address-family"(self: i32) i32;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.get-unicast-hop-limit"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.set-unicast-hop-limit"(self: i32, value: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.get-receive-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.set-receive-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.get-send-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[method]udp-socket.set-send-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/types@0.3.0" fn @"[resource-drop]udp-socket"(handle: i32) void;

    pub const @"[method]udp-socket.send" = @"[async-lower][method]udp-socket.send";
    pub const @"[method]udp-socket.receive" = @"[async-lower][method]udp-socket.receive";
};

// wasi:sockets/ip-name-lookup@0.3.0
pub const sockets_lookup = struct {
    pub extern "wasi:sockets/ip-name-lookup@0.3.0" fn @"[async-lower]resolve-addresses"(name_ptr: [*]const u8, name_len: usize, ret_area: *anyopaque) i32;
    pub const @"resolve-addresses" = @"[async-lower]resolve-addresses";
};

// ============================================================================
// Canonical ABI Return Area Structures & Helpers
// ============================================================================

pub const CanonString = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,

    pub inline fn ptrSlice(self: CanonString) [*]u8 {
        return @ptrFromInt(self.ptr);
    }
};

pub const CanonStringList = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,

    pub inline fn ptrSlice(self: CanonStringList) [*]const CanonString {
        return @ptrFromInt(self.ptr);
    }
};

pub const CanonEnvPair = extern struct {
    k_ptr: u32 = 0,
    k_len: u32 = 0,
    v_ptr: u32 = 0,
    v_len: u32 = 0,

    pub inline fn kPtrSlice(self: CanonEnvPair) [*]u8 {
        return @ptrFromInt(self.k_ptr);
    }

    pub inline fn vPtrSlice(self: CanonEnvPair) [*]u8 {
        return @ptrFromInt(self.v_ptr);
    }
};

pub const CanonEnvList = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,

    pub inline fn ptrSlice(self: CanonEnvList) [*]const CanonEnvPair {
        return @ptrFromInt(self.ptr);
    }
};

pub const CanonPreopenEntry = extern struct {
    handle: i32,
    name_ptr: u32 = 0,
    name_len: u32 = 0,

    pub inline fn namePtrSlice(self: CanonPreopenEntry) [*]const u8 {
        return @ptrFromInt(self.name_ptr);
    }
};

pub const CanonPreopenList = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,

    pub inline fn ptrSlice(self: CanonPreopenList) [*]const CanonPreopenEntry {
        return @ptrFromInt(self.ptr);
    }
};

pub const CanonInstant = extern struct {
    seconds: i64,
    nanoseconds: u32,
    _pad: u32 = 0,
};

pub const CanonDirectoryEntry = extern struct {
    dtype_disc: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    dtype_opt_tag: u8 = 0,
    _pad2: [3]u8 = .{ 0, 0, 0 },
    dtype_opt_ptr: u32 = 0,
    dtype_opt_len: u32 = 0,
    name_ptr: u32 = 0,
    name_len: u32 = 0,

    pub inline fn namePtrSlice(self: CanonDirectoryEntry) [*]u8 {
        return @ptrFromInt(self.name_ptr);
    }
};

// ============================================================================
// Shadow Stack Management, Canary Checks & Dual-Stack Fiber Context Switching
// ============================================================================

threadlocal var simulated_sp: usize = 0;

/// Reads the WebAssembly linear-memory shadow stack pointer (`__stack_pointer`,
/// `global[0]`). On non-Wasm targets (for host unit testing), reads a
/// thread-local simulated stack pointer.
pub inline fn getStackPointer() usize {
    return switch (builtin.cpu.arch) {
        .wasm32 => asm volatile (
            \\.globaltype __stack_pointer, i32
            \\global.get __stack_pointer
            \\local.set %[out]
            : [out] "=r" (-> usize),
        ),
        .wasm64 => asm volatile (
            \\.globaltype __stack_pointer, i64
            \\global.get __stack_pointer
            \\local.set %[out]
            : [out] "=r" (-> usize),
        ),
        else => simulated_sp,
    };
}

/// Writes the WebAssembly linear-memory shadow stack pointer (`__stack_pointer`,
/// `global[0]`). On non-Wasm targets (for host unit testing), updates the
/// thread-local simulated stack pointer.
pub inline fn setStackPointer(sp: usize) void {
    switch (builtin.cpu.arch) {
        .wasm32 => asm volatile (
            \\.globaltype __stack_pointer, i32
            \\local.get %[sp]
            \\global.set __stack_pointer
            :
            : [sp] "r" (sp),
        ),
        .wasm64 => asm volatile (
            \\.globaltype __stack_pointer, i64
            \\local.get %[sp]
            \\global.set __stack_pointer
            :
            : [sp] "r" (sp),
        ),
        else => {
            simulated_sp = sp;
        },
    }
}

pub const stack_canary: u64 = 0xDEAD_BEEF_CAFE_BABE;

/// Per-task / per-fiber linear-memory shadow stack region.
///
/// The stack grows downward from `stack_top` (`@intFromPtr(memory.ptr) + memory.len`)
/// toward `stack_base` (`@intFromPtr(memory.ptr)`). The lowest 16 bytes
/// (`memory[0..16]`) hold two 64-bit `stack_canary` words so `usableBase()`
/// (`stack_base + 16`) preserves 16-byte stack frame alignment while detecting
/// downward stack overflow.
pub const ShadowStack = struct {
    pub const canary_word: u64 = stack_canary;
    pub const canary_size: usize = 16;

    memory: []align(16) u8,
    stack_base: usize,
    stack_top: usize,
    saved_sp: usize,

    pub inline fn init(memory: []align(16) u8) ShadowStack {
        std.debug.assert(memory.len >= canary_size and (memory.len & 0xf) == 0);
        const base = @intFromPtr(memory.ptr);
        const top = base + memory.len;
        var self: ShadowStack = .{
            .memory = memory,
            .stack_base = base,
            .stack_top = top,
            .saved_sp = top,
        };
        self.writeCanary();
        return self;
    }

    pub inline fn usableBase(self: *const ShadowStack) usize {
        return self.stack_base + canary_size;
    }

    pub inline fn writeCanary(self: *ShadowStack) void {
        std.debug.assert(self.memory.len >= canary_size);
        std.mem.writeInt(u64, self.memory[0..8], stack_canary, .little);
        std.mem.writeInt(u64, self.memory[8..16], stack_canary, .little);
    }

    pub inline fn checkCanaryAndBounds(self: *const ShadowStack) bool {
        if (self.memory.len < canary_size) return false;
        const w0 = std.mem.readInt(u64, self.memory[0..8], .little);
        const w1 = std.mem.readInt(u64, self.memory[8..16], .little);
        if (w0 != stack_canary or w1 != stack_canary) return false;
        if (self.saved_sp < self.usableBase() or self.saved_sp > self.stack_top) return false;
        return true;
    }

    pub inline fn verifyCanaryAndBounds(self: *const ShadowStack) void {
        if (!self.checkCanaryAndBounds()) {
            @panic("wasm fiber shadow stack overflow");
        }
    }
};

/// Bounded free-list pool of 16-byte aligned linear-memory shadow stacks.
pub const ShadowStackPool = struct {
    pub const default_max_cached: usize = 16;
    pub const default_stack_size: usize = 64 * 1024;
    pub const max_capacity: usize = 64;

    cached: [max_capacity]ShadowStack = undefined,
    cached_count: usize = 0,
    max_cached: usize = default_max_cached,
    stack_size: usize = default_stack_size,

    pub fn acquire(self: *ShadowStackPool, allocator: std.mem.Allocator) std.mem.Allocator.Error!ShadowStack {
        if (self.cached_count > 0) {
            self.cached_count -= 1;
            var stack = self.cached[self.cached_count];
            stack.saved_sp = stack.stack_top;
            stack.writeCanary();
            return stack;
        }
        const aligned_size = std.mem.alignForward(usize, @max(self.stack_size, ShadowStack.canary_size + 16), 16);
        const mem = try allocator.alignedAlloc(u8, .@"16", aligned_size);
        return ShadowStack.init(mem);
    }

    pub fn release(self: *ShadowStackPool, allocator: std.mem.Allocator, stack: ShadowStack) void {
        if (builtin.mode == .debug or builtin.mode == .safe) {
            stack.verifyCanaryAndBounds();
        }
        const cap = @min(self.max_cached, max_capacity);
        if (self.cached_count < cap and stack.memory.len == std.mem.alignForward(usize, @max(self.stack_size, ShadowStack.canary_size + 16), 16)) {
            var reset_stack = stack;
            reset_stack.saved_sp = reset_stack.stack_top;
            reset_stack.writeCanary();
            self.cached[self.cached_count] = reset_stack;
            self.cached_count += 1;
        } else {
            allocator.free(stack.memory);
        }
    }

    pub fn deinit(self: *ShadowStackPool, allocator: std.mem.Allocator) void {
        for (self.cached[0..self.cached_count]) |stack| {
            allocator.free(stack.memory);
        }
        self.cached_count = 0;
    }
};

/// Returns the currently active WASI Preview 3 stackful task/fiber, if any.
pub inline fn getActiveTask() ?*TaskContext {
    return globalState().active_task;
}

/// Sets the currently active WASI Preview 3 stackful task/fiber.
pub inline fn setActiveTask(task: ?*TaskContext) void {
    globalState().active_task = task;
}

/// Tracks a WASI Preview 3 stackful async task or fiber and coordinates
/// saving/restoring `__stack_pointer` (`global[0]`) across suspensions.
pub const TaskContext = struct {
    pub const Status = enum(u8) {
        initial,
        running,
        suspended,
        completed,

        pub const idle: Status = .initial;
    };
    pub const Subtask = i32;
    pub const WaitableSet = i32;

    shadow_stack: ShadowStack,
    caller_sp: usize = 0,
    prev_task: ?*TaskContext = null,
    subtask: ?Subtask = null,
    waitable_set: ?WaitableSet = null,
    status: Status = .initial,

    pub inline fn init(shadow_stack: ShadowStack) TaskContext {
        return .{
            .shadow_stack = shadow_stack,
        };
    }

    pub inline fn enter(self: *TaskContext) void {
        std.debug.assert(self.status == .initial);
        if (builtin.mode == .debug or builtin.mode == .safe) {
            self.shadow_stack.verifyCanaryAndBounds();
        }
        self.prev_task = getActiveTask();
        setActiveTask(self);
        self.caller_sp = getStackPointer();
        self.status = .running;
        setStackPointer(self.shadow_stack.saved_sp);
    }

    pub inline fn suspendTask(self: *TaskContext) void {
        std.debug.assert(self.status == .running);
        self.shadow_stack.saved_sp = getStackPointer();
        if (builtin.mode == .debug or builtin.mode == .safe) {
            self.shadow_stack.verifyCanaryAndBounds();
        }
        self.status = .suspended;
        setActiveTask(self.prev_task);
        setStackPointer(self.caller_sp);
    }

    pub inline fn resumeTask(self: *TaskContext) void {
        std.debug.assert(self.status == .suspended);
        if (builtin.mode == .debug or builtin.mode == .safe) {
            self.shadow_stack.verifyCanaryAndBounds();
        }
        self.prev_task = getActiveTask();
        setActiveTask(self);
        self.caller_sp = getStackPointer();
        self.status = .running;
        setStackPointer(self.shadow_stack.saved_sp);
    }

    pub inline fn complete(self: *TaskContext, pool: *ShadowStackPool, allocator: std.mem.Allocator) void {
        std.debug.assert(self.status == .running or self.status == .suspended);
        if (self.status == .running) {
            self.shadow_stack.saved_sp = getStackPointer();
        }
        if (builtin.mode == .debug or builtin.mode == .safe) {
            self.shadow_stack.verifyCanaryAndBounds();
        }
        if (self.waitable_set) |ws| {
            if (builtin.os.tag == .wasip3) waitable_set.drop(ws);
            self.waitable_set = null;
        }
        self.status = .completed;
        setActiveTask(self.prev_task);
        self.prev_task = null;
        setStackPointer(self.caller_sp);
        pool.release(allocator, self.shadow_stack);
    }

    /// Acquires a `ShadowStack` from `pool`, enters a new `TaskContext`, invokes
    /// `body_fn` across a `noinline` trampoline boundary so the task body's Wasm
    /// prologue/epilogue operates on the shadow stack without clobbering the
    /// caller's `__stack_pointer`, and completes the task on return.
    pub fn run(
        pool: *ShadowStackPool,
        allocator: std.mem.Allocator,
        ctx: anytype,
        comptime body_fn: anytype,
    ) !BodyReturnType(@TypeOf(body_fn)) {
        const stack = try pool.acquire(allocator);
        var task = TaskContext.init(stack);
        task.enter();
        defer task.complete(pool, allocator);
        return callBodyOnShadowStack(@TypeOf(ctx), body_fn, ctx, &task);
    }

    fn BodyReturnType(comptime Fn: type) type {
        const ret = @typeInfo(Fn).@"fn".return_type.?;
        return switch (@typeInfo(ret)) {
            .error_union => |eu| eu.payload,
            else => ret,
        };
    }

    noinline fn callBodyOnShadowStack(
        comptime Ctx: type,
        comptime body_fn: anytype,
        ctx: Ctx,
        task: *TaskContext,
    ) @typeInfo(@TypeOf(body_fn)).@"fn".return_type.? {
        const param_types = @typeInfo(@TypeOf(body_fn)).@"fn".param_types;
        if (param_types.len == 1) {
            return body_fn(ctx);
        } else if (param_types.len == 2) {
            return body_fn(ctx, task);
        } else {
            @compileError("TaskContext.run body_fn must take (ctx) or (ctx, *TaskContext)");
        }
    }
};

const save_tls_across_suspend = builtin.os.tag == .wasip3 and
    !builtin.single_threaded and
    builtin.zig_backend == .stage2_wasm;

/// The thread-local variables of the main thread, or 0 if they are not known or there are none. `__wasm_task_hook` sets
/// this.
pub var main_tls_base: usize = 0;

/// The value of `__tls_base` while a thread waits, and after its end. The host can call `cabi_realloc` then, before it
/// starts an export. That has to have the variables of the main thread. It also runs during the call of an import, and
/// then it has those of the thread that called it.
inline fn idleTlsBase() usize {
    return if (main_tls_base != 0) main_tls_base else getTlsBase();
}

pub inline fn getTlsBase() usize {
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

pub inline fn setTlsBase(address: usize) void {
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

/// LLVM names an imported function after its module too, such as `"wait|[waitable-set]"`, and its
/// WebAssembly assembler rejects quoted names, so inline assembly cannot call one. The other backends
/// save `__stack_pointer` around a regular call instead.
const can_call_imports_in_asm = builtin.zig_backend == .stage2_wasm;

/// Invokes a 0-argument blocking/yielding canonical built-in while preserving
/// `__stack_pointer` (and `__tls_base` on self-hosted multi-threaded builds) on
/// the per-thread Wasm operand stack so restoring them never touches linear memory.
inline fn callSuspend0(comptime raw_fn: *const fn () callconv(.c) i32) i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    if (comptime !can_call_imports_in_asm) {
        const sp = getStackPointer();
        defer setStackPointer(sp);
        return raw_fn();
    }
    if (comptime save_tls_across_suspend) {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\.globaltype __tls_base, i32
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\.globaltype __tls_base, i64
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [idle] "r" (idleTlsBase()),
              [raw] "X" (raw_fn),
            : .{ .memory = true });
    } else {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\global.get __stack_pointer
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\global.get __stack_pointer
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [raw] "X" (raw_fn),
            : .{ .memory = true });
    }
}

/// Invokes a 1-argument `(i32) -> i32` blocking/yielding canonical built-in while
/// preserving `__stack_pointer` (and `__tls_base` when active) on the Wasm operand stack.
inline fn callSuspend1(comptime raw_fn: *const fn (i32) callconv(.c) i32, arg0: i32) i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    if (comptime !can_call_imports_in_asm) {
        const sp = getStackPointer();
        defer setStackPointer(sp);
        return raw_fn(arg0);
    }
    if (comptime save_tls_across_suspend) {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\.globaltype __tls_base, i32
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\local.get %[a0]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\.globaltype __tls_base, i64
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\local.get %[a0]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [idle] "r" (idleTlsBase()),
              [a0] "r" (arg0),
              [raw] "X" (raw_fn),
            : .{ .memory = true });
    } else {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\global.get __stack_pointer
                \\local.get %[a0]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\global.get __stack_pointer
                \\local.get %[a0]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [a0] "r" (arg0),
              [raw] "X" (raw_fn),
            : .{ .memory = true });
    }
}

/// Calls `waitable-set.wait` while preserving `__stack_pointer` (and `__tls_base`)
/// on the per-thread Wasm operand stack across suspension.
pub noinline fn waitableSetWait(ws: i32, payload_ptr: *[2]i32) i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    if (comptime !can_call_imports_in_asm) {
        const sp = getStackPointer();
        defer setStackPointer(sp);
        return waitable_set.wait(ws, payload_ptr);
    }
    if (comptime save_tls_across_suspend) {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\.globaltype __tls_base, i32
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\.globaltype __tls_base, i64
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [idle] "r" (idleTlsBase()),
              [ws] "r" (ws),
              [payload] "r" (payload_ptr),
              [raw] "X" (&waitable_set.wait),
            : .{ .memory = true });
    } else {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\global.get __stack_pointer
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\global.get __stack_pointer
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [ws] "r" (ws),
              [payload] "r" (payload_ptr),
              [raw] "X" (&waitable_set.wait),
            : .{ .memory = true });
    }
}

pub noinline fn waitableSetPoll(ws: i32, payload_ptr: *[2]i32) i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    if (comptime !can_call_imports_in_asm) {
        const sp = getStackPointer();
        defer setStackPointer(sp);
        return waitable_set.poll(ws, payload_ptr);
    }
    if (comptime save_tls_across_suspend) {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\.globaltype __tls_base, i32
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\.globaltype __tls_base, i64
                \\global.get __stack_pointer
                \\global.get __tls_base
                \\local.get %[idle]
                \\global.set __tls_base
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __tls_base
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [idle] "r" (idleTlsBase()),
              [ws] "r" (ws),
              [payload] "r" (payload_ptr),
              [raw] "X" (&waitable_set.poll),
            : .{ .memory = true });
    } else {
        return asm volatile (switch (builtin.cpu.arch) {
                .wasm32 =>
                \\.globaltype __stack_pointer, i32
                \\global.get __stack_pointer
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                .wasm64 =>
                \\.globaltype __stack_pointer, i64
                \\global.get __stack_pointer
                \\local.get %[ws]
                \\local.get %[payload]
                \\call %[raw]
                \\local.set %[out]
                \\global.set __stack_pointer
                ,
                else => unreachable,
            }
            : [out] "=r" (-> i32),
            : [ws] "r" (ws),
              [payload] "r" (payload_ptr),
              [raw] "X" (&waitable_set.poll),
            : .{ .memory = true });
    }
}

pub noinline fn subtaskCancel(subtask_handle: i32) i32 {
    return callSuspend1(&subtask.cancel, subtask_handle);
}

fn streamU8CancelRead(handle: i32) u32 {
    return @bitCast(callSuspend1(@ptrCast(&stream_u8.@"cancel-read"), handle));
}

fn streamU8CancelWrite(handle: i32) u32 {
    return @bitCast(callSuspend1(@ptrCast(&stream_u8.@"cancel-write"), handle));
}

fn streamTcpCancelRead(handle: i32) u32 {
    return @bitCast(callSuspend1(@ptrCast(&stream_tcp_socket.@"cancel-read"), handle));
}

fn futureU8CancelRead(handle: i32) u32 {
    return @bitCast(callSuspend1(@ptrCast(&future_u8.@"cancel-read"), handle));
}

fn futureTcpSendCancelRead(handle: i32) u32 {
    return @bitCast(callSuspend1(@ptrCast(&future_tcp_send.@"cancel-read"), handle));
}

pub noinline fn threadYield() i32 {
    return callSuspend0(&yield_builtin.yield);
}

pub inline fn threadIndex() i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    return thread_builtin.index();
}

pub inline fn threadResumeLater(tid: i32) void {
    if (comptime builtin.os.tag != .wasip3) return;
    thread_builtin.@"resume-later"(tid);
}

pub noinline fn threadSuspend() i32 {
    return callSuspend0(&thread_builtin.@"suspend");
}

/// Permanently parks an exited thread without touching linear memory again.
pub noinline fn threadParkForever() noreturn {
    if (comptime builtin.os.tag != .wasip3) @trap();
    if (comptime save_tls_across_suspend) setTlsBase(idleTlsBase());
    while (true) {
        if (comptime !can_call_imports_in_asm) {
            _ = thread_builtin.@"suspend"();
            continue;
        }
        asm volatile (
            \\call %[raw]
            \\drop
            :
            : [raw] "X" (&thread_builtin.@"suspend"),
            : .{ .memory = true });
    }
}

pub noinline fn threadSuspendThenResume(tid: i32) i32 {
    return callSuspend1(&thread_builtin.@"suspend-then-resume", tid);
}

pub noinline fn threadYieldThenResume(tid: i32) i32 {
    return callSuspend1(&thread_builtin.@"yield-then-resume", tid);
}

pub noinline fn threadSuspendThenPromote(tid: i32) i32 {
    return callSuspend1(&thread_builtin.@"suspend-then-promote", tid);
}

pub noinline fn threadYieldThenPromote(tid: i32) i32 {
    return callSuspend1(&thread_builtin.@"yield-then-promote", tid);
}

pub inline fn contextGet0() i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    return context_builtin.@"get-i32-0"();
}

pub inline fn contextSet0(val: i32) void {
    if (comptime builtin.os.tag != .wasip3) return;
    context_builtin.@"set-i32-0"(val);
}

pub inline fn contextGet1() i32 {
    if (comptime builtin.os.tag != .wasip3) return 0;
    return context_builtin.@"get-i32-1"();
}

pub inline fn contextSet1(val: i32) void {
    if (comptime builtin.os.tag != .wasip3) return;
    context_builtin.@"set-i32-1"(val);
}

/// Gets the Component Model task-local context pointer (`__wasilibc_task_context_get`
/// semantics, per WebAssembly/wasi-libc#884), backed by `context` slot 0.
pub fn taskContextGet() ?*anyopaque {
    if (comptime builtin.os.tag != .wasip3) return globalState().task_context_main;
    const raw = contextGet0();
    if (raw == 0) return null;
    if (comptime @sizeOf(usize) == 4) {
        return @ptrFromInt(@as(usize, @as(u32, @bitCast(raw))));
    }
    const idx: usize = @intCast(raw - 1);
    const s = globalState();
    if (idx < s.task_context_slots.len) return s.task_context_slots[idx];
    const ext_idx = idx - s.task_context_slots.len;
    if (ext_idx < s.task_context_ext_len) return s.task_context_ext_slots.?[ext_idx];
    return null;
}

/// Sets the Component Model task-local context pointer (`__wasilibc_task_context_set`
/// semantics, per WebAssembly/wasi-libc#884), backed by `context` slot 0.
/// On `wasm64`, maps 64-bit pointers through an inline 64-slot table backed by a
/// dynamically growing overflow table so live tasks never alias a shared slot.
pub fn taskContextSet(ctx: ?*anyopaque) void {
    if (comptime builtin.os.tag != .wasip3) {
        globalState().task_context_main = ctx;
        return;
    }
    if (comptime @sizeOf(usize) == 4) {
        const raw: i32 = @bitCast(@as(u32, @truncate(@intFromPtr(ctx))));
        contextSet0(raw);
        return;
    }
    const s = globalState();
    const slot_id = contextGet0();
    if (ctx == null) {
        if (slot_id > 0) {
            const idx: usize = @intCast(slot_id - 1);
            if (idx < s.task_context_slots.len) {
                s.task_context_slots[idx] = null;
                s.task_context_used[idx] = false;
            } else {
                const ext_idx = idx - s.task_context_slots.len;
                if (ext_idx < s.task_context_ext_len) {
                    s.task_context_ext_slots.?[ext_idx] = null;
                    s.task_context_ext_used.?[ext_idx] = false;
                }
            }
            contextSet0(0);
        }
        return;
    }
    if (slot_id > 0) {
        const idx: usize = @intCast(slot_id - 1);
        if (idx < s.task_context_slots.len) {
            s.task_context_slots[idx] = ctx;
            return;
        }
        const ext_idx = idx - s.task_context_slots.len;
        if (ext_idx < s.task_context_ext_len) {
            s.task_context_ext_slots.?[ext_idx] = ctx;
            return;
        }
    }
    for (&s.task_context_used, 0..) |*used, i| {
        if (!used.*) {
            used.* = true;
            s.task_context_slots[i] = ctx;
            contextSet0(@intCast(i + 1));
            return;
        }
    }
    for (0..s.task_context_ext_len) |i| {
        if (!s.task_context_ext_used.?[i]) {
            s.task_context_ext_used.?[i] = true;
            s.task_context_ext_slots.?[i] = ctx;
            contextSet0(@intCast(s.task_context_slots.len + i + 1));
            return;
        }
    }
    const old_len = s.task_context_ext_len;
    const new_len: usize = if (old_len == 0) 64 else old_len * 2;
    const new_slots = std.heap.wasm_allocator.alloc(?*anyopaque, new_len) catch @panic("wasip3 task context OOM");
    const new_used = std.heap.wasm_allocator.alloc(bool, new_len) catch @panic("wasip3 task context OOM");
    @memset(new_slots, null);
    @memset(new_used, false);
    if (old_len > 0) {
        @memcpy(new_slots[0..old_len], s.task_context_ext_slots.?[0..old_len]);
        @memcpy(new_used[0..old_len], s.task_context_ext_used.?[0..old_len]);
        std.heap.wasm_allocator.free(s.task_context_ext_slots.?[0..old_len]);
        std.heap.wasm_allocator.free(s.task_context_ext_used.?[0..old_len]);
    }
    s.task_context_ext_slots = new_slots.ptr;
    s.task_context_ext_used = new_used.ptr;
    s.task_context_ext_len = new_len;
    new_used[old_len] = true;
    new_slots[old_len] = ctx;
    contextSet0(@intCast(s.task_context_slots.len + old_len + 1));
}

/// Arguments passed to `spawnCooperativeThread` and placed on the child's shadow stack.
/// `stack_top` MUST remain at byte offset 0 because `coopThreadTrampoline` loads it directly.
pub const CoopStartArgs = extern struct {
    stack_top: usize,
    entry: *const fn (usize) callconv(.c) void,
    arg: usize,
};

fn coopThreadDispatch(args: *CoopStartArgs) callconv(.c) void {
    const entry = args.entry;
    const arg = args.arg;
    entry(arg);
    if (comptime save_tls_across_suspend) setTlsBase(idleTlsBase());
}

noinline fn coopThreadTrampoline(_: usize) callconv(.naked) void {
    if (comptime builtin.os.tag != .wasip3) unreachable;
    asm volatile (switch (builtin.cpu.arch) {
            .wasm32 =>
            \\.globaltype __stack_pointer, i32
            \\local.get 0
            \\i32.load 0
            \\global.set __stack_pointer
            \\local.get 0
            \\call %[dispatch]
            \\return
            ,
            .wasm64 =>
            \\.globaltype __stack_pointer, i64
            \\local.get 0
            \\i64.load 0
            \\global.set __stack_pointer
            \\local.get 0
            \\call %[dispatch]
            \\return
            ,
            else => unreachable,
        }
        :
        : [dispatch] "X" (&coopThreadDispatch),
    );
}

/// Creates a new suspended WASI 0.3.3 cooperative thread that switches to
/// `args.stack_top` before invoking `args.entry(args.arg)`. Returns the new
/// thread index (`>= 0`), or `-1` on resource exhaustion (component-model#760).
pub fn spawnCooperativeThread(args: *CoopStartArgs) i32 {
    if (comptime builtin.os.tag != .wasip3) return -1;
    std.debug.assert((args.stack_top & 0xf) == 0);
    // Lazily activate per-FD cooperative locking only once a second thread is
    // actually spawned so single-threaded builds keep zero `🧵` imports.
    const s = globalState();
    if (s.fd_lock_wait_fn == null) {
        s.fd_lock_wait_fn = &futexWait;
        s.fd_lock_wake_fn = &futexWake;
    }
    return thread_builtin.@"new-indirect"(@intFromPtr(&coopThreadTrampoline), @intFromPtr(args));
}

// ============================================================================
// Shared Cooperative Futex (Indefinite + Timed)
// ============================================================================

pub const futex_bucket_count: usize = 64;

pub const WaitNode = extern struct {
    kind: u32 = 0, // 0 = tid (indefinite), 1 = future (timed)
    tid_or_future: i32 = 0,
    woken: bool = false,
    addr: usize = 0,
    prev: ?*WaitNode = null,
    next: ?*WaitNode = null,
};

pub const FutexWaitResult = enum(u8) {
    ok,
    again,
    timedout,
};

fn futexBucketIndex(addr: usize) usize {
    const h: u32 = @truncate((addr >> 2) *% 0x9E3779B1);
    return @intCast(h >> (32 - @ctz(@as(u32, futex_bucket_count))));
}

fn waitlistPushBack(head: *?*WaitNode, node: *WaitNode) void {
    node.next = null;
    node.woken = false;
    if (head.*) |first| {
        var tail = first;
        while (tail.next) |n| tail = n;
        tail.next = node;
        node.prev = tail;
    } else {
        node.prev = null;
        head.* = node;
    }
}

fn waitlistRemove(head: *?*WaitNode, node: *WaitNode) void {
    if (node.prev) |p| {
        p.next = node.next;
    } else if (head.* == node) {
        head.* = node.next;
    }
    if (node.next) |n| {
        n.prev = node.prev;
    }
    node.prev = null;
    node.next = null;
}

/// Lets another thread end what a thread waits for between `begin` and `end`. `std.Io.Threaded` cancels tasks with it.
///
/// Sockets, `fd_read` from standard input, and `fd_write` to standard output and standard error return `INTR`, unless
/// they have already sent or received something. `resolveAddressesFiltered` returns `other`. `waitClock`, `futexWait`
/// and `futexTimedWait` return early. All other functions ignore the request.
pub const Interrupt = extern struct {
    /// Stays set until `begin`, so that the thread does not start to wait after the request.
    requested: bool = false,
    /// What the thread waits for in `futexWait` or `futexTimedWait`.
    node: ?*WaitNode = null,
    /// Where the writable end of the future is that ends all other waits.
    wake_slot: ?*i32 = null,
    /// For `wake_slot`, if nothing else can end the wait.
    wake_tx: i32 = -1,

    /// Threads are cooperative, so without them, nothing can request it.
    pub const is_supported = builtin.os.tag == .wasip3 and !builtin.single_threaded;

    threadlocal var active: ?*Interrupt = null;

    /// libc has a copy of this file, and of `active`. `State.active_interrupt_fn` lets it use the one that is set.
    fn getActive() callconv(.c) ?*Interrupt {
        return active;
    }

    /// The interrupt must stay valid until `end`.
    pub fn begin(interrupt: *Interrupt) void {
        interrupt.* = .{};
        active = interrupt;
        globalState().active_interrupt_fn = &getActive;
    }

    pub fn end() void {
        active = null;
    }

    /// The thread of this interrupt must be between `begin` and `end`.
    pub fn request(interrupt: *Interrupt) void {
        interrupt.requested = true;
        if (interrupt.node) |node| {
            // Otherwise, `futexWake` has already ended the wait.
            if (!node.woken) {
                waitlistRemove(&globalState().futex_buckets[futexBucketIndex(node.addr)], node);
                node.woken = true;
                resumeWaiter(node);
            }
        }
        if (interrupt.wake_slot) |slot| signalWakeFuture(slot);
    }

    inline fn get() ?*Interrupt {
        if (!is_supported) return null;
        const active_fn = globalState().active_interrupt_fn orelse return null;
        return active_fn();
    }

    inline fn isRequested() bool {
        return if (get()) |interrupt| interrupt.requested else false;
    }

    /// Returns the place for the writable end of the future that ends the wait, if there has to be one.
    inline fn startWait(wake_slot: ?*i32) ?*i32 {
        const interrupt = get() orelse return wake_slot;
        interrupt.wake_slot = wake_slot orelse &interrupt.wake_tx;
        return interrupt.wake_slot;
    }

    inline fn endWait() void {
        if (get()) |interrupt| interrupt.wake_slot = null;
    }

    /// The error for a wait that did not end with a result.
    inline fn errnoOr(other: wasi.errno_t) wasi.errno_t {
        return if (isRequested()) .INTR else other;
    }
};

/// For programs that only sleep, so that they do not need all of `poll_oneoff`.
pub fn waitClock(clock_id: wasi.clockid_t, timeout_ns: u64, is_abstime: bool) void {
    _ = awaitAsyncCallInterruptible(startClockWait(clock_id, timeout_ns, is_abstime));
}

fn startClockWait(clock_id: wasi.clockid_t, timeout_ns: u64, is_abstime: bool) i32 {
    if (is_abstime and clock_id == .MONOTONIC) {
        return @"wait-until"(timeout_ns);
    }
    if (is_abstime and clock_id == .REALTIME) {
        var now: CanonInstant = .{ .seconds = 0, .nanoseconds = 0 };
        system_clock.now(&now);
        const now_sec: u64 = if (now.seconds < 0) 0 else @intCast(now.seconds);
        const now_ns: u64 = now_sec *| std.time.ns_per_s +| @as(u64, now.nanoseconds);
        const delta_ns: u64 = if (timeout_ns <= now_ns) 0 else timeout_ns - now_ns;
        return @"wait-for"(delta_ns);
    }
    return @"wait-for"(timeout_ns);
}

/// Suspends the calling cooperative thread if `addr.* == expect`, until woken
/// by `futexWake(addr, ...)`. Uses stack-allocated nodes (cannot OOM).
pub fn futexWait(addr: *const u32, expect: u32) FutexWaitResult {
    if (@atomicLoad(u32, addr, .acquire) != expect) return .again;
    if (comptime builtin.os.tag != .wasip3) return .ok;

    const bucket = &globalState().futex_buckets[futexBucketIndex(@intFromPtr(addr))];
    var node: WaitNode = .{
        .kind = 0,
        .tid_or_future = threadIndex(),
        .woken = false,
        .addr = @intFromPtr(addr),
    };
    waitlistPushBack(bucket, &node);
    const interrupt = Interrupt.get();
    if (interrupt) |i| i.node = &node;
    _ = threadSuspend();
    if (interrupt) |i| i.node = null;
    if (!node.woken) {
        waitlistRemove(bucket, &node);
    }
    return .ok;
}

/// Suspends the calling cooperative thread if `addr.* == expect`, racing a
/// `futexWake` notification against a clock deadline.
pub fn futexTimedWait(
    addr: *const u32,
    expect: u32,
    clock_id: wasi.clockid_t,
    timeout_ns: u64,
    is_abstime: bool,
) FutexWaitResult {
    if (@atomicLoad(u32, addr, .acquire) != expect) return .again;
    if (comptime builtin.os.tag != .wasip3) return .timedout;

    if (is_abstime and clock_id == .REALTIME) {
        var now: CanonInstant = .{ .seconds = 0, .nanoseconds = 0 };
        system_clock.now(&now);
        const now_sec: u64 = if (now.seconds < 0) 0 else @intCast(now.seconds);
        const now_ns: u64 = now_sec *| std.time.ns_per_s +| @as(u64, now.nanoseconds);
        if (timeout_ns <= now_ns) return .timedout;
    }

    const callstatus = startClockWait(clock_id, timeout_ns, is_abstime);
    const ustatus: u32 = @bitCast(callstatus);
    if ((ustatus & 0xf) == 2) return .timedout; // already returned
    const clock_subtask: i32 = @intCast(ustatus >> 4);

    const pair = future_u8.new();
    const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
    const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));
    var rx_byte: u8 = 0;
    const read_rc = future_u8.@"read-async"(rx, &rx_byte);
    if (read_rc != BLOCKED) {
        _ = subtaskCancel(clock_subtask);
        subtask.drop(clock_subtask);
        future_u8.@"drop-readable"(rx);
        future_u8.@"drop-writable"(tx);
        return .ok;
    }

    const bucket = &globalState().futex_buckets[futexBucketIndex(@intFromPtr(addr))];
    var node: WaitNode = .{
        .kind = 1,
        .tid_or_future = tx,
        .woken = false,
        .addr = @intFromPtr(addr),
    };
    waitlistPushBack(bucket, &node);
    const interrupt = Interrupt.get();
    if (interrupt) |i| i.node = &node;
    defer if (interrupt) |i| {
        i.node = null;
    };

    const ws = waitable_set.new();
    waitable.join(rx, ws);
    waitable.join(clock_subtask, ws);

    var payload: [2]i32 = .{ 0, 0 };
    var event_code: i32 = 0;
    while (true) {
        event_code = waitableSetWait(ws, &payload);
        if (event_code == @backingInt(EventCode.subtask) and payload[0] == clock_subtask and (@as(u32, @bitCast(payload[1])) & 0xf) == 2) {
            break;
        }
        if (event_code == @backingInt(EventCode.future_read) and payload[0] == rx) {
            break;
        }
    }

    waitable.join(rx, 0);
    waitable.join(clock_subtask, 0);

    if (event_code == @backingInt(EventCode.subtask)) {
        const cancel_rc = future_u8.@"cancel-read"(rx);
        if ((cancel_rc & 0xf) == 0) {
            // Waker completed the future concurrently before cancellation.
            node.woken = true;
        }
    } else {
        _ = subtaskCancel(clock_subtask);
    }

    subtask.drop(clock_subtask);
    future_u8.@"drop-readable"(rx);
    waitable_set.drop(ws);

    if (!node.woken) {
        waitlistRemove(bucket, &node);
        // Writable future end cannot be dropped without writing or observing DROPPED.
        const dummy: u8 = 0;
        _ = future_u8.@"write-async"(tx, &dummy);
    }
    future_u8.@"drop-writable"(tx);

    return if (node.woken) .ok else .timedout;
}

/// Wakes up to `max_waiters` cooperative threads waiting on `addr` in FIFO order.
/// When `yield_to_last` is true and the final woken waiter is an indefinite waiter,
/// transfers control directly to it via `thread.yield-then-resume`.
pub fn futexWake(addr: *const u32, max_waiters: u32, yield_to_last: bool) u32 {
    if (max_waiters == 0) return 0;
    const bucket = &globalState().futex_buckets[futexBucketIndex(@intFromPtr(addr))];
    const target_addr = @intFromPtr(addr);

    // Dequeue matching waiters up front so a woken thread re-enqueueing itself
    // cannot be observed during this wake call.
    var to_wake_head: ?*WaitNode = null;
    var to_wake_tail: ?*WaitNode = null;
    var remaining = max_waiters;
    var cur = bucket.*;
    while (remaining > 0 and cur != null) {
        const node = cur.?;
        cur = node.next;
        if (node.addr == target_addr) {
            waitlistRemove(bucket, node);
            node.woken = true;
            node.prev = to_wake_tail;
            node.next = null;
            if (to_wake_tail) |t| {
                t.next = node;
            } else {
                to_wake_head = node;
            }
            to_wake_tail = node;
            remaining -= 1;
        }
    }

    var woken: u32 = 0;
    var wake_cur = to_wake_head;
    while (wake_cur) |node| {
        const next = node.next;
        node.prev = null;
        node.next = null;
        if (comptime builtin.os.tag == .wasip3) {
            if (node.kind == 0 and next == null and yield_to_last) {
                _ = threadYieldThenResume(node.tid_or_future);
            } else {
                resumeWaiter(node);
            }
        }
        woken += 1;
        wake_cur = next;
    }
    return woken;
}

/// The node must not be in a list any more.
fn resumeWaiter(node: *const WaitNode) void {
    if (node.kind == 0) {
        threadResumeLater(node.tid_or_future);
    } else {
        const dummy: u8 = 0;
        _ = future_u8.@"write-async"(node.tid_or_future, &dummy);
    }
}

fn acquireWaitableSet() i32 {
    if (getActiveTask()) |task| {
        if (task.waitable_set) |ws| return ws;
        const ws = if (builtin.os.tag == .wasip3) waitable_set.new() else 1;
        task.waitable_set = ws;
        return ws;
    }
    const s = globalState();
    if (s.root_waitable_set <= 0) {
        s.root_waitable_set = if (builtin.os.tag == .wasip3) waitable_set.new() else 1;
    }
    return s.root_waitable_set;
}

fn waitReady(waitable_handle: i32) u32 {
    const active_task = getActiveTask();
    const ws = if (active_task != null)
        acquireWaitableSet()
    else if (builtin.os.tag == .wasip3)
        waitable_set.new()
    else
        1;
    defer if (active_task == null and builtin.os.tag == .wasip3) waitable_set.drop(ws);

    waitable.join(waitable_handle, ws);
    var payload: [2]i32 = .{ 0, 0 };
    while (true) {
        var event_code: i32 = 0;
        if (active_task) |task| {
            task.waitable_set = ws;
            task.suspendTask();
            defer task.resumeTask();
            event_code = waitableSetWait(ws, &payload);
        } else {
            event_code = waitableSetWait(ws, &payload);
        }
        if (event_code != 0 and payload[0] == waitable_handle) break;
    }
    waitable.join(waitable_handle, 0);
    return @bitCast(payload[1]);
}

pub fn awaitAsyncCall(callstatus: i32) void {
    const ustatus: u32 = @bitCast(callstatus);
    const state = ustatus & 0xf;
    const subtask_handle: i32 = @intCast(ustatus >> 4);
    if (state != 2) { // 2 == RETURNED
        const active_task = getActiveTask();
        const ws = if (active_task != null)
            acquireWaitableSet()
        else if (builtin.os.tag == .wasip3)
            waitable_set.new()
        else
            1;
        defer if (active_task == null and builtin.os.tag == .wasip3) waitable_set.drop(ws);

        waitable.join(subtask_handle, ws);
        var payload: [2]i32 = .{ 0, 0 };
        while (true) {
            if (active_task) |task| {
                task.subtask = subtask_handle;
                task.waitable_set = ws;
                task.suspendTask();
                defer {
                    task.resumeTask();
                    task.subtask = null;
                }
                _ = waitableSetWait(ws, &payload);
            } else {
                _ = waitableSetWait(ws, &payload);
            }
            if (payload[0] == subtask_handle and (@as(u32, @bitCast(payload[1])) & 0xf) == 2) break;
        }
        waitable.join(subtask_handle, 0);
        subtask.drop(subtask_handle);
    }
}

/// Returns false if the call was canceled because of an interrupt.
fn awaitAsyncCallInterruptible(callstatus: i32) bool {
    if (Interrupt.get() != null) return awaitSubtaskTimed(callstatus, false, 0, null);
    awaitAsyncCall(callstatus);
    return true;
}

pub fn cliErrorCodeToErrno(code: u8) wasi.errno_t {
    return switch (code) {
        0 => .IO, // io
        1 => .ILSEQ, // illegal-byte-sequence
        2 => .PIPE, // pipe
        else => .IO,
    };
}

pub fn errorCodeToErrno(code: u32) wasi.errno_t {
    return switch (code) {
        0 => .ACCES, // access
        1 => .ALREADY, // already
        2 => .BADF, // bad-descriptor
        3 => .BUSY, // busy
        4 => .DEADLK, // deadlock
        5 => .DQUOT, // quota
        6 => .EXIST, // exist
        7 => .FBIG, // file-too-large
        8 => .ILSEQ, // illegal-byte-sequence
        9 => .INPROGRESS, // in-progress
        10 => .INTR, // interrupted
        11 => .INVAL, // invalid
        12 => .IO, // io
        13 => .ISDIR, // is-directory
        14 => .LOOP, // loop
        15 => .MLINK, // too-many-links
        16 => .MSGSIZE, // message-size
        17 => .NAMETOOLONG, // name-too-long
        18 => .NODEV, // no-device
        19 => .NOENT, // no-entry
        20 => .NOLCK, // no-lock
        21 => .NOMEM, // insufficient-memory
        22 => .NOSPC, // insufficient-space
        23 => .NOTDIR, // not-directory
        24 => .NOTEMPTY, // not-empty
        25 => .NOTRECOVERABLE, // not-recoverable
        26 => .OPNOTSUPP, // unsupported
        27 => .NOTTY, // no-tty
        28 => .NXIO, // no-such-device
        29 => .OVERFLOW, // overflow
        30 => .PERM, // not-permitted
        31 => .PIPE, // pipe
        32 => .ROFS, // read-only
        33 => .SPIPE, // invalid-seek
        34 => .TXTBSY, // text-file-busy
        35 => .XDEV, // cross-device
        36 => .IO, // other(option<string>)
        else => .IO,
    };
}

pub fn descriptorTypeToFiletype(dtype: u8) wasi.filetype_t {
    return switch (dtype) {
        0 => .BLOCK_DEVICE, // block-device
        1 => .CHARACTER_DEVICE, // character-device
        2 => .DIRECTORY, // directory
        3 => .UNKNOWN, // fifo
        4 => .SYMBOLIC_LINK, // symbolic-link
        5 => .REGULAR_FILE, // regular-file
        6 => .SOCKET_STREAM, // socket
        else => .UNKNOWN, // other(option<string>)
    };
}

fn freeErrorCodePayload(err_bytes: *const [16]u8) void {
    if (err_bytes[0] == 36 and err_bytes[4] != 0) {
        const ptr_addr: usize = std.mem.readInt(u32, err_bytes[8..12], .little);
        const len: usize = std.mem.readInt(u32, err_bytes[12..16], .little);
        if (len > 0) freeGuestSlice(@ptrFromInt(ptr_addr), len);
    }
}

fn freeDescriptorTypePayload(dtype_bytes: *const [16]u8) void {
    if (dtype_bytes[0] == 7 and dtype_bytes[4] != 0) {
        const ptr_addr: usize = std.mem.readInt(u32, dtype_bytes[8..12], .little);
        const len: usize = std.mem.readInt(u32, dtype_bytes[12..16], .little);
        if (len > 0) freeGuestSlice(@ptrFromInt(ptr_addr), len);
    }
}

pub fn descriptorResult20ToErrno(ret: *const [20]u8) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    freeErrorCodePayload(ret[4..20]);
    return errorCodeToErrno(ret[4]);
}

pub fn descriptorStatResultToErrno(ret: *const [112]u8) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    freeErrorCodePayload(ret[8..24]);
    return errorCodeToErrno(ret[8]);
}

fn optionInstantToTimestamp(opt: *const [24]u8) wasi.timestamp_t {
    if (opt[0] == 0) return 0;
    const sec_signed = std.mem.readInt(i64, opt[8..16], .little);
    if (sec_signed < 0) return 0;
    const sec: u64 = @intCast(sec_signed);
    const nsec = std.mem.readInt(u32, opt[16..20], .little);
    return sec *| std.time.ns_per_s +| nsec;
}

pub fn writeFilestatFromDescriptorStat(ret: *const [112]u8, buf: *wasi.filestat_t) void {
    freeDescriptorTypePayload(ret[8..24]);
    buf.* = .{
        .dev = 0,
        .ino = 0,
        .filetype = descriptorTypeToFiletype(ret[8]),
        .nlink = std.mem.readInt(u64, ret[24..32], .little),
        .size = std.mem.readInt(u64, ret[32..40], .little),
        .atim = optionInstantToTimestamp(ret[40..64]),
        .mtim = optionInstantToTimestamp(ret[64..88]),
        .ctim = optionInstantToTimestamp(ret[88..112]),
    };
}

pub fn translateLookupFlags(dirflags: wasi.lookupflags_t) u32 {
    return if (dirflags.SYMLINK_FOLLOW) 1 else 0;
}

pub fn translateOpenFlags(oflags: wasi.oflags_t) u32 {
    var open_flags: u32 = 0;
    if (oflags.CREAT) open_flags |= 1;
    if (oflags.DIRECTORY) open_flags |= 2;
    if (oflags.EXCL) open_flags |= 4;
    if (oflags.TRUNC) open_flags |= 8;
    return open_flags;
}

pub fn translateDescriptorFlags(
    fs_rights_base: wasi.rights_t,
    oflags: wasi.oflags_t,
    fs_flags: wasi.fdflags_t,
) u32 {
    var desc_flags: u32 = 0;
    if (fs_rights_base.FD_READ or fs_rights_base.FD_READDIR) desc_flags |= 1;
    if (fs_rights_base.FD_WRITE or fs_rights_base.FD_ALLOCATE or fs_rights_base.FD_FILESTAT_SET_SIZE or oflags.TRUNC) desc_flags |= 2;
    if (fs_flags.SYNC) desc_flags |= 4;
    if (fs_flags.DSYNC) desc_flags |= 8;
    if (fs_flags.RSYNC) desc_flags |= 16;
    const has_mutate_dir_rights =
        fs_rights_base.PATH_CREATE_DIRECTORY or
        fs_rights_base.PATH_CREATE_FILE or
        fs_rights_base.PATH_LINK_SOURCE or
        fs_rights_base.PATH_LINK_TARGET or
        fs_rights_base.PATH_RENAME_SOURCE or
        fs_rights_base.PATH_RENAME_TARGET or
        fs_rights_base.PATH_FILESTAT_SET_SIZE or
        fs_rights_base.PATH_FILESTAT_SET_TIMES or
        fs_rights_base.PATH_SYMLINK or
        fs_rights_base.PATH_REMOVE_DIRECTORY or
        fs_rights_base.PATH_UNLINK_FILE;
    if (!oflags.CREAT and !oflags.TRUNC and (oflags.DIRECTORY or has_mutate_dir_rights)) {
        desc_flags |= 32;
    }
    if (desc_flags == 0) desc_flags = 1;
    return desc_flags;
}

pub const NewTimestamp = struct {
    tag: u8,
    sec: i64,
    nsec: u32,
};

pub fn decodeFstTimestamps(
    st_atim: wasi.timestamp_t,
    st_mtim: wasi.timestamp_t,
    fstflags: wasi.fstflags_t,
) ?struct { atim: NewTimestamp, mtim: NewTimestamp } {
    if (fstflags.ATIM and fstflags.ATIM_NOW) return null;
    if (fstflags.MTIM and fstflags.MTIM_NOW) return null;

    const atim: NewTimestamp = if (fstflags.ATIM_NOW) .{
        .tag = 1,
        .sec = 0,
        .nsec = 0,
    } else if (fstflags.ATIM) .{
        .tag = 2,
        .sec = @intCast(@min(st_atim / std.time.ns_per_s, @as(u64, std.math.maxInt(i64)))),
        .nsec = @intCast(st_atim % std.time.ns_per_s),
    } else .{
        .tag = 0,
        .sec = 0,
        .nsec = 0,
    };

    const mtim: NewTimestamp = if (fstflags.MTIM_NOW) .{
        .tag = 1,
        .sec = 0,
        .nsec = 0,
    } else if (fstflags.MTIM) .{
        .tag = 2,
        .sec = @intCast(@min(st_mtim / std.time.ns_per_s, @as(u64, std.math.maxInt(i64)))),
        .nsec = @intCast(st_mtim % std.time.ns_per_s),
    } else .{
        .tag = 0,
        .sec = 0,
        .nsec = 0,
    };

    return .{ .atim = atim, .mtim = mtim };
}

pub fn packSetTimesParams(handle: i32, atim: NewTimestamp, mtim: NewTimestamp) [56]u8 {
    var params: [56]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], handle, .little);
    params[8] = atim.tag;
    std.mem.writeInt(i64, params[16..24], atim.sec, .little);
    std.mem.writeInt(u32, params[24..28], atim.nsec, .little);
    params[32] = mtim.tag;
    std.mem.writeInt(i64, params[40..48], mtim.sec, .little);
    std.mem.writeInt(u32, params[48..52], mtim.nsec, .little);
    return params;
}

pub fn packSetTimesAtParams(
    handle: i32,
    path_flags: u32,
    path_ptr: usize,
    path_len: usize,
    atim: NewTimestamp,
    mtim: NewTimestamp,
) [64]u8 {
    var params: [64]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], handle, .little);
    params[4] = @truncate(path_flags);
    std.mem.writeInt(u32, params[8..12], @intCast(path_ptr), .little);
    std.mem.writeInt(u32, params[12..16], @intCast(path_len), .little);
    params[16] = atim.tag;
    std.mem.writeInt(i64, params[24..32], atim.sec, .little);
    std.mem.writeInt(u32, params[32..36], atim.nsec, .little);
    params[40] = mtim.tag;
    std.mem.writeInt(i64, params[48..56], mtim.sec, .little);
    std.mem.writeInt(u32, params[56..60], mtim.nsec, .little);
    return params;
}

pub fn packLinkAtParams(
    old_handle: i32,
    old_path_flags: u32,
    old_path_ptr: usize,
    old_path_len: usize,
    new_handle: i32,
    new_path_ptr: usize,
    new_path_len: usize,
) [28]u8 {
    var params: [28]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], old_handle, .little);
    params[4] = @truncate(old_path_flags);
    std.mem.writeInt(u32, params[8..12], @intCast(old_path_ptr), .little);
    std.mem.writeInt(u32, params[12..16], @intCast(old_path_len), .little);
    std.mem.writeInt(i32, params[16..20], new_handle, .little);
    std.mem.writeInt(u32, params[20..24], @intCast(new_path_ptr), .little);
    std.mem.writeInt(u32, params[24..28], @intCast(new_path_len), .little);
    return params;
}

pub fn packOpenAtParams(
    handle: i32,
    path_flags: u32,
    path_ptr: usize,
    path_len: usize,
    open_flags: u32,
    desc_flags: u32,
) [20]u8 {
    var params: [20]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], handle, .little);
    params[4] = @truncate(path_flags);
    std.mem.writeInt(u32, params[8..12], @intCast(path_ptr), .little);
    std.mem.writeInt(u32, params[12..16], @intCast(path_len), .little);
    params[16] = @truncate(open_flags);
    params[17] = @truncate(desc_flags);
    return params;
}

pub fn packRenameAtParams(
    old_handle: i32,
    old_path_ptr: usize,
    old_path_len: usize,
    new_handle: i32,
    new_path_ptr: usize,
    new_path_len: usize,
) [24]u8 {
    var params: [24]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], old_handle, .little);
    std.mem.writeInt(u32, params[4..8], @intCast(old_path_ptr), .little);
    std.mem.writeInt(u32, params[8..12], @intCast(old_path_len), .little);
    std.mem.writeInt(i32, params[12..16], new_handle, .little);
    std.mem.writeInt(u32, params[16..20], @intCast(new_path_ptr), .little);
    std.mem.writeInt(u32, params[20..24], @intCast(new_path_len), .little);
    return params;
}

pub fn packSymlinkAtParams(
    handle: i32,
    old_path_ptr: usize,
    old_path_len: usize,
    new_path_ptr: usize,
    new_path_len: usize,
) [20]u8 {
    var params: [20]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], handle, .little);
    std.mem.writeInt(u32, params[4..8], @intCast(old_path_ptr), .little);
    std.mem.writeInt(u32, params[8..12], @intCast(old_path_len), .little);
    std.mem.writeInt(u32, params[12..16], @intCast(new_path_ptr), .little);
    std.mem.writeInt(u32, params[16..20], @intCast(new_path_len), .little);
    return params;
}

fn freeGuestSlice(ptr: [*]u8, len: usize) void {
    freeGuestSliceAligned(ptr, len, .@"1");
}

fn freeGuestSliceAligned(ptr: [*]u8, len: usize, alignment: std.mem.Alignment) void {
    // With libc, `cabi_realloc` allocates from the libc heap.
    if (comptime builtin.link_libc) {
        if (len > 0) std.c.free(ptr);
    } else if (comptime builtin.cpu.arch.isWasm() and (builtin.single_threaded or builtin.os.tag == .wasip3)) {
        if (len > 0) {
            std.heap.wasm_allocator.rawFree(ptr[0..len], alignment, @returnAddress());
        }
    }
}

// ============================================================================
// WASI Sockets 0.3.0 Canonical ABI Types & Packing Helpers
// ============================================================================

pub const FdKind = enum(u8) {
    file = 0,
    tcp_socket = 1,
    udp_socket = 2,
};

pub const IpAddressFamily = enum(u8) {
    ipv4 = 0,
    ipv6 = 1,
};

pub const IpAddress = extern struct {
    family: IpAddressFamily = .ipv4,
    _pad: [3]u8 = .{ 0, 0, 0 },
    /// IPv4 uses bytes[0..4]; IPv6 uses bytes[0..16] in network (big-endian) byte order.
    bytes: [16]u8 = @splat(0),
};

pub const IpSocketAddress = extern struct {
    family: IpAddressFamily = .ipv4,
    _pad: u8 = 0,
    /// Host byte order port.
    port: u16 = 0,
    /// IPv4 uses bytes[0..4]; IPv6 uses bytes[0..16] in network (big-endian) byte order.
    bytes: [16]u8 = @splat(0),
    flow_info: u32 = 0,
    scope_id: u32 = 0,
};

pub const SockMsgFlags = packed struct(u32) {
    peek: bool = false,
    trunc: bool = false,
    dontwait: bool = false,
    waitall: bool = false,
    nosignal: bool = false,
    _pad: u27 = 0,
};

pub const LookupError = enum(u8) {
    success = 0,
    access_denied = 1,
    invalid_argument = 2,
    name_unresolvable = 3,
    temporary_resolver_failure = 4,
    permanent_resolver_failure = 5,
    other = 6,
};

pub const SocketStateEnum = enum(u8) {
    unbound = 0,
    bound = 1,
    listening = 2,
    connecting = 3,
    connected = 4,
    closed = 5,
};

pub const SocketErrorContext = enum {
    generic,
    bind,
    connect,
    listen,
    accept,
    io,
    getpeername,
    getsockname,
    udp_send,
};

pub fn socketErrorCodeToErrno(code: u32) wasi.errno_t {
    return switch (code) {
        0 => .ACCES, // access-denied
        1 => .OPNOTSUPP, // not-supported
        2 => .INVAL, // invalid-argument
        3 => .NOMEM, // out-of-memory
        4 => .TIMEDOUT, // timeout
        5 => .INVAL, // invalid-state
        6 => .ADDRNOTAVAIL, // address-not-bindable
        7 => .ADDRINUSE, // address-in-use
        8 => .HOSTUNREACH, // remote-unreachable
        9 => .CONNREFUSED, // connection-refused
        10 => .PIPE, // connection-broken
        11 => .CONNRESET, // connection-reset
        12 => .CONNABORTED, // connection-aborted
        13 => .MSGSIZE, // datagram-too-large
        14 => .IO, // other(option<string>)
        else => .IO,
    };
}

pub fn socketErrorCodeToErrnoCtx(code: u32, ctx: SocketErrorContext, state: SocketStateEnum) wasi.errno_t {
    if (code == 5) { // invalid-state
        return switch (ctx) {
            .bind => .INVAL,
            .connect => switch (state) {
                .connecting => .ALREADY,
                .connected => .ISCONN,
                .listening => .OPNOTSUPP,
                else => .INVAL,
            },
            .listen => switch (state) {
                .connected => .ISCONN,
                else => .INVAL,
            },
            .accept => .INVAL,
            .io, .getpeername => .NOTCONN,
            .getsockname => .INVAL,
            .udp_send => .INVAL,
            .generic => .INVAL,
        };
    }
    return socketErrorCodeToErrno(code);
}

pub fn lookupErrorCodeToError(code: u32) LookupError {
    return switch (code) {
        0 => .access_denied,
        1 => .invalid_argument,
        2 => .name_unresolvable,
        3 => .temporary_resolver_failure,
        4 => .permanent_resolver_failure,
        5 => .other,
        else => .other,
    };
}

fn freeSocketErrorPayload(err_bytes: *const [16]u8) void {
    if (err_bytes[0] == 14 and err_bytes[4] != 0) {
        const ptr_addr: usize = std.mem.readInt(u32, err_bytes[8..12], .little);
        const len: usize = std.mem.readInt(u32, err_bytes[12..16], .little);
        if (len > 0) freeGuestSlice(@ptrFromInt(ptr_addr), len);
    }
}

fn freeLookupErrorPayload(err_bytes: *const [16]u8) void {
    if (err_bytes[0] == 5 and err_bytes[4] != 0) {
        const ptr_addr: usize = std.mem.readInt(u32, err_bytes[8..12], .little);
        const len: usize = std.mem.readInt(u32, err_bytes[12..16], .little);
        if (len > 0) freeGuestSlice(@ptrFromInt(ptr_addr), len);
    }
}

pub fn socketResult20ToErrno(ret: *const [20]u8) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    freeSocketErrorPayload(ret[4..20]);
    return socketErrorCodeToErrno(ret[4]);
}

pub fn socketResult20ToErrnoCtx(ret: *const [20]u8, ctx: SocketErrorContext, state: SocketStateEnum) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    freeSocketErrorPayload(ret[4..20]);
    return socketErrorCodeToErrnoCtx(ret[4], ctx, state);
}

pub fn socketResult24ToErrno(ret: *const [24]u8) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    freeSocketErrorPayload(ret[8..24]);
    return socketErrorCodeToErrno(ret[8]);
}

pub fn encodeIpSocketAddress(addr: IpSocketAddress) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[0] = @backingInt(addr.family);
    std.mem.writeInt(u16, out[4..6], addr.port, .little);
    switch (addr.family) {
        .ipv4 => {
            @memcpy(out[6..10], addr.bytes[0..4]);
        },
        .ipv6 => {
            std.mem.writeInt(u32, out[8..12], addr.flow_info, .little);
            for (0..8) |i| {
                const seg = std.mem.readInt(u16, addr.bytes[i * 2 ..][0..2], .big);
                std.mem.writeInt(u16, out[12 + i * 2 ..][0..2], seg, .little);
            }
            std.mem.writeInt(u32, out[28..32], addr.scope_id, .little);
        },
    }
    return out;
}

pub fn decodeIpSocketAddress(raw: *const [32]u8) IpSocketAddress {
    var addr: IpSocketAddress = .{};
    if (raw[0] == 0) {
        addr.family = .ipv4;
        addr.port = std.mem.readInt(u16, raw[4..6], .little);
        @memcpy(addr.bytes[0..4], raw[6..10]);
    } else {
        addr.family = .ipv6;
        addr.port = std.mem.readInt(u16, raw[4..6], .little);
        addr.flow_info = std.mem.readInt(u32, raw[8..12], .little);
        for (0..8) |i| {
            const seg = std.mem.readInt(u16, raw[12 + i * 2 ..][0..2], .little);
            std.mem.writeInt(u16, addr.bytes[i * 2 ..][0..2], seg, .big);
        }
        addr.scope_id = std.mem.readInt(u32, raw[28..32], .little);
    }
    return addr;
}

pub fn decodeIpAddress(raw: *const [18]u8) IpAddress {
    var addr: IpAddress = .{};
    if (raw[0] == 0) {
        addr.family = .ipv4;
        @memcpy(addr.bytes[0..4], raw[2..6]);
    } else {
        addr.family = .ipv6;
        for (0..8) |i| {
            const seg = std.mem.readInt(u16, raw[2 + i * 2 ..][0..2], .little);
            std.mem.writeInt(u16, addr.bytes[i * 2 ..][0..2], seg, .big);
        }
    }
    return addr;
}

pub fn flatIpSocketAddress(addr: IpSocketAddress) [12]i32 {
    var out: [12]i32 = @splat(0);
    out[0] = @backingInt(addr.family);
    out[1] = addr.port;
    switch (addr.family) {
        .ipv4 => {
            out[2] = addr.bytes[0];
            out[3] = addr.bytes[1];
            out[4] = addr.bytes[2];
            out[5] = addr.bytes[3];
        },
        .ipv6 => {
            out[2] = @bitCast(addr.flow_info);
            for (0..8) |i| {
                out[3 + i] = std.mem.readInt(u16, addr.bytes[i * 2 ..][0..2], .big);
            }
            out[11] = @bitCast(addr.scope_id);
        },
    }
    return out;
}

pub fn packTcpConnectParams(handle: i32, addr: IpSocketAddress) [36]u8 {
    var params: [36]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], handle, .little);
    const enc = encodeIpSocketAddress(addr);
    @memcpy(params[4..36], &enc);
    return params;
}

pub fn packUdpSendParams(handle: i32, data_ptr: usize, data_len: usize, remote: ?IpSocketAddress) [48]u8 {
    var params: [48]u8 = @splat(0);
    std.mem.writeInt(i32, params[0..4], handle, .little);
    std.mem.writeInt(u32, params[4..8], @intCast(data_ptr), .little);
    std.mem.writeInt(u32, params[8..12], @intCast(data_len), .little);
    if (remote) |r| {
        params[12] = 1;
        const enc = encodeIpSocketAddress(r);
        @memcpy(params[16..48], &enc);
    } else {
        params[12] = 0;
    }
    return params;
}

const max_canon_stream_len: usize = 0x0fff_ffff;

pub const SocketState = extern struct {
    ref_count: u32 = 1,
    kind: FdKind = .tcp_socket,
    family: IpAddressFamily = .ipv4,
    state: SocketStateEnum = .unbound,
    nonblocking: bool = false,
    reuseaddr: bool = true,
    /// WASI cannot turn off Nagle's algorithm; this only remembers the request.
    nodelay: bool = false,
    closing: bool = false,
    rd_closed: bool = false,
    wr_closed: bool = false,
    rd_eof: bool = false,
    listen_eof: bool = false,
    has_pending_udp: bool = false,
    udp_bound: bool = false,
    udp_connected: bool = false,
    conn_waiting: bool = false,
    wr_backpressure: bool = false,
    handle: i32 = -1,
    rd_lock: u32 = 0,
    wr_lock: u32 = 0,
    conn_lock: u32 = 0,
    rd_wake_tx: i32 = -1,
    wr_wake_tx: i32 = -1,
    /// Waits that use the socket without a lock, see `endAsyncPoll`.
    rd_poll: ?*AsyncPoll = null,
    wr_poll: ?*AsyncPoll = null,
    conn_poll: ?*AsyncPoll = null,
    rd_err: u16 = 0,
    wr_err: u16 = 0,
    pending_error: u16 = 0,
    pending_udp_err: u16 = 0,
    rcvtimeo_ns: u64 = 0,
    sndtimeo_ns: u64 = 0,
    listen_stream: i32 = -1,
    pending_accept_handle: i32 = -1,
    pending_accept_slot: i32 = -1,
    connect_subtask: i32 = -1,
    connect_params: [36]u8 align(4) = @splat(0),
    connect_ret: [20]u8 align(4) = @splat(0),
    send_stream: i32 = -1,
    send_fut: i32 = -1,
    recv_stream: i32 = -1,
    recv_fut: i32 = -1,
    peek_head: usize = 0,
    peek_len: usize = 0,
    rx_buf: [4096]u8 = @splat(0),
    udp_recv_ret: [44]u8 align(4) = @splat(0),
    pending_udp_ptr: usize = 0,
    pending_udp_len: usize = 0,
    pending_udp_addr: IpSocketAddress = .{},
};

pub const SockOps = extern struct {
    release: *const fn (*SocketState) callconv(.c) void,
    close: *const fn (*SocketState) callconv(.c) void,
    read: *const fn (*SocketState, [*]const wasi.iovec_t, usize, *usize) callconv(.c) wasi.errno_t,
    write: *const fn (*SocketState, [*]const wasi.ciovec_t, usize, *usize) callconv(.c) wasi.errno_t,
    accept: *const fn (*SocketState, wasi.fdflags_t, *wasi.fd_t) callconv(.c) wasi.errno_t,
    recv: *const fn (*SocketState, [*]wasi.iovec_t, usize, wasi.riflags_t, *usize, *wasi.roflags_t) callconv(.c) wasi.errno_t,
    send: *const fn (*SocketState, [*]const wasi.ciovec_t, usize, wasi.siflags_t, *usize) callconv(.c) wasi.errno_t,
    shutdown: *const fn (*SocketState, wasi.sdflags_t) callconv(.c) wasi.errno_t,
    poll: *const fn (*const wasi.subscription_t, *wasi.event_t, usize, *usize) callconv(.c) wasi.errno_t,
};

fn writeStreamU8Iovs(
    tx: i32,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    comptime waitWrite: fn (tx: i32) u32,
) usize {
    var total: usize = 0;
    outer: for (0..iovs_len) |i| {
        const iov = iovs[i];
        var off: usize = 0;
        while (off < iov.len) {
            var rc = stream_u8.@"write-async"(tx, iov.base + off, iov.len - off);
            if (@as(u32, @truncate(rc)) == BLOCKED) {
                rc = waitWrite(tx);
            }
            const status = rc & 0xf;
            const count: usize = @intCast(rc >> 4);
            off += count;
            total += count;
            if (status == 1 or status == 2) {
                break :outer;
            }
        }
    }
    return total;
}

/// An interrupt cancels the part of the write that the host has not accepted yet.
fn waitWriteInterruptible(tx: i32) u32 {
    if (Interrupt.get() == null) return waitReady(tx);
    const waited = waitWaitableTimed(tx, 0, null);
    return if (waited.ready) waited.payload else streamU8CancelWrite(tx);
}

/// What interrupted writes to standard output or standard error have left.
///
/// The host accepts bytes from a stream, and tells with a future when it has written them. Each write has its own
/// stream, and nothing orders the streams. An interrupt can't take back the bytes that the host has accepted. So they
/// count as written, and their future stays here. All writes that start later and `finish` wait for it. If the host
/// could not write the bytes, the next write returns the error.
pub const Output = extern struct {
    first: ?*Pending = null,
    /// How many futures have been left here so far.
    left_count: u32 = 0,
    /// How many of them are gone. Threads can wait for a change, see `is_waiting`.
    done_count: u32 = 0,
    /// Whether a thread waits for the future of `first`. Only one can do that.
    is_waiting: bool = false,
    /// Not null after an interrupted write.
    finish_fn: ?*const fn (*Output) callconv(.c) void = null,

    const Pending = extern struct {
        future: i32,
        next: ?*Pending = null,
    };

    /// `Future` has the functions of the future that `writeViaStream` returns.
    pub fn write(
        output: *Output,
        comptime Future: type,
        comptime writeViaStream: fn (i32) callconv(.c) i32,
        iovs: [*]const wasi.ciovec_t,
        iovs_len: usize,
        nwritten: *usize,
    ) wasi.errno_t {
        const earlier_err = output.wait(Future) orelse return .INTR;
        if (earlier_err != .SUCCESS) return earlier_err;

        const pair = stream_u8.new();
        const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
        const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));
        const future = writeViaStream(rx);
        nwritten.* = writeStreamU8Iovs(tx, iovs, iovs_len, waitWriteInterruptible);
        stream_u8.@"drop-writable"(tx);
        if (awaitCliFutureInterruptible(Future, future)) |err| return err;

        if (nwritten.* == 0) {
            Future.@"drop-readable"(future);
            return .INTR;
        }
        const pending = std.heap.wasm_allocator.create(Pending) catch return awaitCliFuture(Future, future);
        pending.* = .{ .future = future };
        var end = &output.first;
        while (end.*) |other| end = &other.next;
        end.* = pending;
        output.left_count +%= 1;
        output.finish_fn = &struct {
            fn finish(o: *Output) callconv(.c) void {
                while (o.first != null) _ = o.wait(Future) orelse return;
            }
        }.finish;
        return .SUCCESS;
    }

    /// Waits for all futures that have been left here before. Returns null if there was an interrupt.
    fn wait(output: *Output, comptime Future: type) ?wasi.errno_t {
        const count = output.left_count;
        while (@as(i32, @bitCast(count -% output.done_count)) > 0) {
            if (output.is_waiting) {
                if (Interrupt.isRequested()) return null;
                _ = globalState().fd_lock_wait_fn.?(&output.done_count, output.done_count);
                continue;
            }
            const pending = output.first.?;
            output.is_waiting = true;
            const result = awaitCliFutureInterruptible(Future, pending.future);
            output.is_waiting = false;
            if (result != null) {
                output.first = pending.next;
                output.done_count +%= 1;
                std.heap.wasm_allocator.destroy(pending);
            }
            // After an interrupt, one of them waits for the same future.
            _ = globalState().fd_lock_wake_fn.?(&output.done_count, std.math.maxInt(u32), false);
            const err = result orelse return null;
            if (err != .SUCCESS) return err;
        }
        return .SUCCESS;
    }

    /// Waits until the host has written the bytes of all interrupted writes.
    pub fn finish(output: *Output) void {
        if (output.finish_fn) |finish_fn| finish_fn(output);
    }
};

/// Has to run before the program ends. `proc_exit` does it too.
pub fn finishOutputs() void {
    if (Interrupt.is_supported) for (&globalState().outputs) |*output| output.finish();
}

/// Returns null if there was an interrupt, and the future is still not ready.
fn awaitCliFutureInterruptible(comptime Fut: type, fut_handle: i32) ?wasi.errno_t {
    if (Interrupt.get() == null) return awaitCliFuture(Fut, fut_handle);
    var fut_ret: [2]u8 align(4) = @splat(0);
    if (Fut.@"read-async"(fut_handle, &fut_ret) == BLOCKED and !waitWaitableTimed(fut_handle, 0, null).ready) {
        const rc: u32 = @bitCast(callSuspend1(@ptrCast(&Fut.@"cancel-read"), fut_handle));
        if (rc & 0xf == 2) return null;
    }
    Fut.@"drop-readable"(fut_handle);
    return if (fut_ret[0] != 0) cliErrorCodeToErrno(fut_ret[1]) else .SUCCESS;
}

fn awaitCliFuture(comptime Fut: type, fut_handle: i32) wasi.errno_t {
    var fut_ret: [2]u8 align(4) = @splat(0);
    var frc = Fut.@"read-async"(fut_handle, &fut_ret);
    if (frc == BLOCKED) {
        frc = waitReady(fut_handle);
    }
    Fut.@"drop-readable"(fut_handle);
    if (fut_ret[0] != 0) return cliErrorCodeToErrno(fut_ret[1]);
    return .SUCCESS;
}

fn awaitFsFuture(comptime Fut: type, fut_handle: i32) wasi.errno_t {
    var fut_ret: [20]u8 align(4) = @splat(0);
    var frc = Fut.@"read-async"(fut_handle, &fut_ret);
    if (frc == BLOCKED) {
        frc = waitReady(fut_handle);
    }
    Fut.@"drop-readable"(fut_handle);
    return descriptorResult20ToErrno(&fut_ret);
}

// ============================================================================
// Descriptor Table State
// ============================================================================

/// Enough for small programs. `growFdTable` adds more.
const static_fds = 128;
/// There can be about a million descriptors.
const max_fd_blocks = 13;

/// The defaults are 0, so that `State` does not make programs larger. No handle is 0.
const FdEntry = extern struct {
    in_use: bool = false,
    reserved: bool = false,
    is_preopen: bool = false,
    append: bool = false,
    nonblocking: bool = false,
    kind: FdKind = .file,
    handle: i32 = 0,
    position: u64 = 0,
    preopen_name_ptr: ?[*]const u8 = null,
    preopen_name_len: usize = 0,
    read_stream: i32 = 0,
    read_fut: i32 = 0,
    read_stream_offset: u64 = 0,
    lock: u32 = 0,
    sock: ?*SocketState = null,
};

const filesystem_device: wasi.device_t = 1;

pub const State = extern struct {
    fd_table: [static_fds]FdEntry = @splat(.{}),
    /// The entries after `fd_table`, see `fdSlot`.
    fd_blocks: [max_fd_blocks]?[*]FdEntry = @splat(null),
    preopens_initialized: bool = false,
    preopens_count: usize = 0,
    cached_args: CanonStringList = .{ .ptr = 0, .len = 0 },
    args_initialized: bool = false,
    cached_env: CanonEnvList = .{ .ptr = 0, .len = 0 },
    env_initialized: bool = false,
    active_task: ?*TaskContext = null,
    root_waitable_set: i32 = 0,
    futex_buckets: [futex_bucket_count]?*WaitNode = @splat(null),
    task_context_main: ?*anyopaque = null,
    task_context_slots: [64]?*anyopaque = @splat(null),
    task_context_used: [64]bool = @splat(false),
    task_context_ext_slots: ?[*]?*anyopaque = null,
    task_context_ext_used: ?[*]bool = null,
    task_context_ext_len: usize = 0,
    fd_lock_wait_fn: ?*const fn (*const u32, u32) FutexWaitResult = null,
    fd_lock_wake_fn: ?*const fn (*const u32, u32, bool) u32 = null,
    sock_ops: ?*const SockOps = null,
    /// Null until something can be interrupted.
    active_interrupt_fn: ?*const fn () callconv(.c) ?*Interrupt = null,
    /// For the next `poll_oneoff`, see `pollWaitables`.
    poll_waitables: ?[*]PollWaitable = null,
    poll_waitables_len: usize = 0,
    /// All waits that have not been destroyed.
    async_polls: ?*AsyncPoll = null,
    async_poll_lock: u32 = 0,
    stdin_peek: StdinPeek = .{},
    /// Standard output and standard error.
    outputs: [2]Output = @splat(.{}),
    /// Whether standard input, output, or error has been closed or replaced. If so, only `fd_table` counts for this
    /// descriptor.
    closed_streams: [3]bool = @splat(false),
};

/// A read from standard input that `poll` started. If the time is over before there is input, it
/// stays in progress for the next `poll` or `fd_read`, so that no input gets lost.
const StdinPeek = extern struct {
    state: enum(u8) { none, pending, data, ended } = .none,
    /// Whether the stream ended after `data`.
    is_last: bool = false,
    /// Held during every read, so that a thread that polls does not take input from one that reads.
    lock: u32 = 0,
    /// A wait that uses the stream without the lock, see `endAsyncPoll`.
    poll: ?*AsyncPoll = null,
    stream: i32 = 0,
    future: i32 = 0,
    start: usize = 0,
    end: usize = 0,
    buffer: [*]u8 = undefined,
    /// Not null after the first `poll`, so that programs without `poll` do not need these functions.
    read_fn: ?*const fn (*StdinPeek, []u8, *usize) ?wasi.errno_t = null,
    discard_fn: ?*const fn (*StdinPeek) void = null,

    var static_buffer: [1024]u8 = undefined;

    /// Returns whether there is input, or the input is at its end. If not, `stream` is a waitable.
    fn ready(peek: *StdinPeek) bool {
        if (peek.state == .none) {
            var pair: [2]i32 = .{ 0, 0 };
            stdin_mod.@"read-via-stream"(&pair);
            peek.stream = pair[0];
            peek.future = pair[1];
            peek.buffer = &static_buffer;
            peek.read_fn = &read;
            peek.discard_fn = &discard;
            peek.state = .pending;
            const rc: u32 = @truncate(stream_u8.@"read-async"(peek.stream, peek.buffer, static_buffer.len));
            if (rc != BLOCKED) peek.finish(rc);
        }
        return peek.state != .pending;
    }

    fn finish(peek: *StdinPeek, rc: u32) void {
        stream_u8.@"drop-readable"(peek.stream);
        peek.start = 0;
        peek.end = rc >> 4;
        peek.is_last = rc & 0xf == 1;
        peek.state = if (peek.end == 0 and peek.is_last) .ended else .data;
        if (!peek.is_last) future_stdin.@"drop-readable"(peek.future);
    }

    /// Returns null if there is nothing from `poll`, then the caller has to read itself.
    fn read(peek: *StdinPeek, buffer: []u8, nread: *usize) ?wasi.errno_t {
        if (peek.state == .none) return null;
        if (peek.state == .pending) peek.finish(streamU8CancelRead(peek.stream));
        if (peek.state == .ended) {
            peek.state = .none;
            return awaitCliFuture(future_stdin, peek.future);
        }
        const input = peek.buffer[peek.start..peek.end];
        const count = @min(input.len, buffer.len);
        @memcpy(buffer[0..count], input[0..count]);
        peek.start += count;
        if (count == input.len) peek.state = if (peek.is_last) .ended else .none;
        nread.* = count;
        return if (count != 0) .SUCCESS else null;
    }

    /// Cancels the read, and drops its result. The stream must not be in a waitable set.
    fn discard(peek: *StdinPeek) void {
        // This also returns the result of a read that has completed without an event so far.
        if (peek.state == .pending) peek.finish(streamU8CancelRead(peek.stream));
        // If the input is not at its end, `finish` has already dropped the future.
        if (peek.state != .none and peek.is_last) future_stdin.@"drop-readable"(peek.future);
        peek.state = .none;
    }

    fn event(peek: *const StdinPeek, userdata: wasi.userdata_t) wasi.event_t {
        return .{
            .userdata = userdata,
            .@"error" = .SUCCESS,
            .type = .FD_READ,
            .fd_readwrite = .{ .nbytes = peek.end - peek.start, .flags = 0 },
        };
    }
};

pub var local_state: State = .{};

inline fn globalState() *State {
    if (builtin.os.tag == .wasip3 and builtin.link_libc) {
        return @extern(*State, .{ .name = "__zig_wasip3_state" });
    }
    return &local_state;
}

fn initPreopens() void {
    const s = globalState();
    if (s.preopens_initialized) return;
    s.preopens_initialized = true;

    var list: CanonPreopenList = .{ .ptr = 0, .len = 0 };
    if (builtin.os.tag == .wasip3) @"get-directories"(&list);

    const count = @min(@as(usize, list.len), static_fds - 3);
    s.preopens_count = count;
    const entries = list.ptrSlice();
    for (0..count) |i| {
        const entry = entries[i];
        s.fd_table[3 + i] = .{
            .in_use = true,
            .is_preopen = true,
            .append = false,
            .nonblocking = false,
            .handle = entry.handle,
            .position = 0,
            .preopen_name_ptr = entry.namePtrSlice(),
            .preopen_name_len = entry.name_len,
        };
    }
}

/// Whether this is standard input, output, or error, and not a descriptor that got its number later.
fn isStdStream(fd: wasi.fd_t) bool {
    return fd >= 0 and fd <= 2 and !globalState().closed_streams[@intCast(fd)];
}

/// If another thread has the lock, it reads or polls. As on Linux, it still does that with standard input, so this does
/// not wait for it.
fn discardStdinPeek() void {
    const peek = &globalState().stdin_peek;
    if (!tryLockWord(&peek.lock)) return;
    defer unlockWord(&peek.lock);
    endAsyncPoll(&peek.poll);
    if (peek.discard_fn) |discard| discard(peek);
}

/// If this is not a terminal, WASI does not tell what it is.
fn stdStreamFiletype(fd: wasi.fd_t) wasi.filetype_t {
    var ret: [2]i32 = .{ 0, 0 };
    switch (fd) {
        0 => terminal.@"get-terminal-stdin"(&ret),
        1 => terminal.@"get-terminal-stdout"(&ret),
        else => terminal.@"get-terminal-stderr"(&ret),
    }
    if (ret[0] & 0xff == 0) return .UNKNOWN;
    if (fd == 0) {
        terminal.@"[resource-drop]terminal-input"(ret[1]);
    } else {
        terminal.@"[resource-drop]terminal-output"(ret[1]);
    }
    return .CHARACTER_DEVICE;
}

/// Each block has as many entries as there are before it. Entries never move, because threads wait for their locks.
fn fdBlockIndex(idx: usize) usize {
    return std.math.log2_int(usize, idx / static_fds);
}

/// Returns null if the table has no entry for this descriptor.
fn fdSlot(idx: usize) ?*FdEntry {
    const s = globalState();
    if (idx < static_fds) return &s.fd_table[idx];
    const block_idx = fdBlockIndex(idx);
    if (block_idx >= max_fd_blocks) return null;
    const block = s.fd_blocks[block_idx] orelse return null;
    return &block[idx - (@as(usize, static_fds) << @intCast(block_idx))];
}

/// Adds the block that starts with this descriptor.
fn growFdTable(idx: usize) ?*FdEntry {
    const block_idx = fdBlockIndex(idx);
    if (block_idx >= max_fd_blocks) return null;
    const block = std.heap.wasm_allocator.alloc(FdEntry, idx) catch return null;
    @memset(block, .{});
    globalState().fd_blocks[block_idx] = block.ptr;
    return &block[0];
}

/// Returns null for the standard streams too.
fn getFdEntry(fd: wasi.fd_t) ?*FdEntry {
    initPreopens();
    if (fd < 0) return null;
    const entry = fdSlot(@intCast(fd)) orelse return null;
    return if (entry.in_use) entry else null;
}

/// The value of a lock that nobody has, but that is for the thread that `unlockWord` has woken. Otherwise, 0 is free, 1
/// is locked, and 2 is locked and other threads can wait for it.
const lock_for_waiter = 3;

/// This can't wait, so it also takes a lock that is for another thread. That one waits again, and gets it later.
fn tryLockWord(word: *u32) bool {
    if (globalState().fd_lock_wait_fn == null) return true;
    switch (word.*) {
        0 => word.* = 1,
        lock_for_waiter => word.* = 2,
        else => return false,
    }
    return true;
}

fn lockWord(word: *u32) void {
    _ = lockWordInner(word, null);
}

/// Returns false without the lock if there was an interrupt.
fn lockWordInterruptible(word: *u32) bool {
    return lockWordInner(word, Interrupt.get());
}

fn lockWordInner(word: *u32, interrupt: ?*const Interrupt) bool {
    const wait_fn = globalState().fd_lock_wait_fn orelse return true;
    if (word.* == 0) {
        word.* = 1;
        return true;
    }
    while (true) {
        if (word.* != lock_for_waiter) word.* = 2;
        if (interrupt) |i| if (i.requested) return false;
        _ = wait_fn(word, word.*);
        if (word.* == 0 or word.* == lock_for_waiter) {
            // Preserve contended state (2) on slow-path acquire so any remaining
            // queued waiters are woken when this thread unlocks.
            word.* = 2;
            return true;
        }
    }
}

/// A thread that waits gets the lock next. Otherwise, a thread that locks and unlocks in a loop would keep it forever:
/// threads are cooperative, and it waits for the host while it has the lock.
fn unlockWord(word: *u32) void {
    const wake_fn = globalState().fd_lock_wake_fn orelse return;
    word.* = if (word.* == 2 and wake_fn(word, 1, false) != 0) lock_for_waiter else 0;
}

fn lockFdEntry(entry: *FdEntry) void {
    lockWord(&entry.lock);
}

fn unlockFdEntry(entry: *FdEntry) void {
    unlockWord(&entry.lock);
}

fn lockFd(fd: wasi.fd_t) ?*FdEntry {
    const entry = getFdEntry(fd) orelse return null;
    lockFdEntry(entry);
    if (!entry.in_use) {
        unlockFdEntry(entry);
        return null;
    }
    return entry;
}

fn clearFdEntryFields(entry: *FdEntry) void {
    entry.in_use = false;
    entry.reserved = false;
    entry.is_preopen = false;
    entry.append = false;
    entry.nonblocking = false;
    entry.kind = .file;
    entry.handle = 0;
    entry.position = 0;
    entry.preopen_name_ptr = null;
    entry.preopen_name_len = 0;
    entry.read_stream = 0;
    entry.read_fut = 0;
    entry.read_stream_offset = 0;
    entry.sock = null;
}

fn acquireSocket(fd: wasi.fd_t) struct { sock: ?*SocketState, err: wasi.errno_t } {
    if (isStdStream(fd)) return .{ .sock = null, .err = .NOTSOCK };
    const entry = lockFd(fd) orelse return .{ .sock = null, .err = .BADF };
    if (entry.kind == .file) {
        unlockFdEntry(entry);
        return .{ .sock = null, .err = .NOTSOCK };
    }
    const sock = entry.sock orelse {
        unlockFdEntry(entry);
        return .{ .sock = null, .err = .BADF };
    };
    sock.ref_count += 1;
    unlockFdEntry(entry);
    return .{ .sock = sock, .err = .SUCCESS };
}

fn dropFuture(comptime Fut: type, fut_handle: i32) void {
    if (fut_handle >= 0) {
        if (builtin.os.tag == .wasip3) Fut.@"drop-readable"(fut_handle);
    }
}

fn dropReadStream(entry: *FdEntry) void {
    if (entry.read_stream != 0) {
        if (builtin.os.tag == .wasip3) stream_u8.@"drop-readable"(entry.read_stream);
        entry.read_stream = 0;
    }
    if (entry.read_fut != 0) {
        dropFuture(future_fs_read, entry.read_fut);
        entry.read_fut = 0;
    }
    entry.read_stream_offset = 0;
}

/// No other descriptor has the same handle.
fn invalidateReadStreamsForEntry(target: *FdEntry) void {
    if (target.kind == .file) dropReadStream(target);
}

fn invalidateAllReadStreams() void {
    var idx: usize = 0;
    while (fdSlot(idx)) |entry| : (idx += 1) {
        if (entry.in_use and entry.kind == .file) {
            dropReadStream(entry);
        }
    }
}

const ResolvedPath = struct {
    entry: *FdEntry,
    path: [*]const u8,
    path_len: usize,
};

fn stripPreopenPrefix(name: []const u8) []const u8 {
    var s = name;
    while (true) {
        if (s.len > 0 and s[0] == '/') {
            s = s[1..];
        } else if (s.len >= 2 and s[0] == '.' and s[1] == '/') {
            s = s[2..];
        } else if (s.len == 1 and s[0] == '.') {
            s = s[1..];
        } else {
            break;
        }
    }
    while (s.len > 0 and s[s.len - 1] == '/') {
        s = s[0 .. s.len - 1];
    }
    return s;
}

fn resolvePathEntry(fd: wasi.fd_t, path: [*]const u8, path_len: usize) ?ResolvedPath {
    const base_entry = getFdEntry(fd) orelse return null;
    if (base_entry.kind != .file) return null;
    if (path_len == 0 or path[0] != '/') {
        return .{ .entry = base_entry, .path = path, .path_len = path_len };
    }
    var p = path[0..path_len];
    while (p.len > 0 and p[0] == '/') p = p[1..];

    const s = globalState();
    var best_entry: ?*FdEntry = null;
    var best_len: usize = 0;
    for (0..s.preopens_count) |i| {
        const pre = &s.fd_table[3 + i];
        if (!pre.in_use or !pre.is_preopen) continue;
        const raw_name = pre.preopen_name_ptr.?[0..pre.preopen_name_len];
        const prefix = stripPreopenPrefix(raw_name);
        if (prefix.len == 0) {
            // Only match root "/" preopen (not ".") as a fallback for absolute paths.
            if (raw_name.len > 0 and raw_name[0] == '/' and best_entry == null) {
                best_entry = pre;
                best_len = 0;
            }
        } else if (std.mem.startsWith(u8, p, prefix) and (p.len == prefix.len or p[prefix.len] == '/')) {
            if (best_entry == null or prefix.len > best_len) {
                best_entry = pre;
                best_len = prefix.len;
            }
        }
    }
    const matched = best_entry orelse return .{ .entry = base_entry, .path = path, .path_len = path_len };
    var rel = p[best_len..];
    while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
    if (rel.len == 0) rel = ".";
    return .{ .entry = matched, .path = rel.ptr, .path_len = rel.len };
}

/// Reserves the lowest descriptor that is not open, as POSIX requires.
fn allocUserFdSlot() ?usize {
    initPreopens();
    var idx: usize = 0;
    while (true) : (idx += 1) {
        if (isStdStream(@intCast(idx))) continue;
        const entry = fdSlot(idx) orelse growFdTable(idx) orelse return null;
        if (!entry.in_use and !entry.reserved) {
            entry.reserved = true;
            return idx;
        }
    }
}

fn releaseUserFdSlot(idx: usize) void {
    fdSlot(idx).?.reserved = false;
}

// ============================================================================
// WASI Preview 1 Wrapper Functions
// ============================================================================

fn ensureArgs() CanonStringList {
    const s = globalState();
    if (!s.args_initialized) {
        s.args_initialized = true;
        @"get-arguments"(&s.cached_args);
    }
    return s.cached_args;
}

pub fn args_sizes_get(argc: *usize, argv_buf_size: *usize) callconv(.c) wasi.errno_t {
    const list = ensureArgs();
    const args = list.ptrSlice();
    var total_bytes: usize = 0;
    for (0..list.len) |i| {
        total_bytes += args[i].len + 1;
    }
    argc.* = list.len;
    argv_buf_size.* = total_bytes;
    return .SUCCESS;
}

pub fn args_get(argv: [*][*:0]u8, argv_buf: [*]u8) callconv(.c) wasi.errno_t {
    const list = ensureArgs();
    const args = list.ptrSlice();
    var buf_offset: usize = 0;
    for (0..list.len) |i| {
        const arg = args[i];
        const dst = argv_buf + buf_offset;
        if (arg.len > 0) {
            @memcpy(dst[0..arg.len], arg.ptrSlice()[0..arg.len]);
        }
        dst[arg.len] = 0;
        argv[i] = @ptrCast(dst);
        buf_offset += arg.len + 1;
    }
    return .SUCCESS;
}

fn ensureEnv() CanonEnvList {
    const s = globalState();
    if (!s.env_initialized) {
        s.env_initialized = true;
        @"get-environment"(&s.cached_env);
    }
    return s.cached_env;
}

pub fn environ_sizes_get(environ_count: *usize, environ_buf_size: *usize) callconv(.c) wasi.errno_t {
    const list = ensureEnv();
    const pairs = list.ptrSlice();
    var total_bytes: usize = 0;
    for (0..list.len) |i| {
        const pair = pairs[i];
        total_bytes += pair.k_len + 1 + pair.v_len + 1;
    }
    environ_count.* = list.len;
    environ_buf_size.* = total_bytes;
    return .SUCCESS;
}

pub fn environ_get(environ: [*][*:0]u8, environ_buf: [*]u8) callconv(.c) wasi.errno_t {
    const list = ensureEnv();
    const pairs = list.ptrSlice();
    var buf_offset: usize = 0;
    for (0..list.len) |i| {
        const pair = pairs[i];
        const dst = environ_buf + buf_offset;
        if (pair.k_len > 0) {
            @memcpy(dst[0..pair.k_len], pair.kPtrSlice()[0..pair.k_len]);
        }
        dst[pair.k_len] = '=';
        if (pair.v_len > 0) {
            @memcpy(dst[pair.k_len + 1 ..][0..pair.v_len], pair.vPtrSlice()[0..pair.v_len]);
        }
        dst[pair.k_len + 1 + pair.v_len] = 0;
        environ[i] = @ptrCast(dst);
        buf_offset += pair.k_len + 1 + pair.v_len + 1;
    }
    return .SUCCESS;
}

pub fn clock_res_get(clock_id: wasi.clockid_t, resolution: *wasi.timestamp_t) callconv(.c) wasi.errno_t {
    switch (clock_id) {
        .REALTIME => {
            resolution.* = system_clock.@"get-resolution"();
            return .SUCCESS;
        },
        .MONOTONIC => {
            resolution.* = monotonic_clock.@"get-resolution"();
            return .SUCCESS;
        },
        else => return .INVAL,
    }
}

pub fn clock_time_get(clock_id: wasi.clockid_t, precision: wasi.timestamp_t, timestamp: *wasi.timestamp_t) callconv(.c) wasi.errno_t {
    _ = precision;
    switch (clock_id) {
        .REALTIME => {
            var inst: CanonInstant = .{ .seconds = 0, .nanoseconds = 0 };
            system_clock.now(&inst);
            const sec: u64 = if (inst.seconds < 0) 0 else @intCast(inst.seconds);
            timestamp.* = sec *| std.time.ns_per_s +| inst.nanoseconds;
            return .SUCCESS;
        },
        .MONOTONIC => {
            timestamp.* = monotonic_clock.now();
            return .SUCCESS;
        },
        else => return .INVAL,
    }
}

pub fn fd_advise(fd: wasi.fd_t, offset: wasi.filesize_t, len: wasi.filesize_t, advice: wasi.advice_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .SPIPE;
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.advise"(entry.handle, offset, len, @backingInt(advice), &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn fd_allocate(fd: wasi.fd_t, offset: wasi.filesize_t, len: wasi.filesize_t) callconv(.c) wasi.errno_t {
    _ = offset;
    _ = len;
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .SPIPE;
    return .OPNOTSUPP;
}

pub fn fd_close(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) {
        globalState().closed_streams[@intCast(fd)] = true;
        if (fd == 0) discardStdinPeek();
        return .SUCCESS;
    }
    const entry = lockFd(fd) orelse return .BADF;
    if (entry.kind != .file) {
        const sock = entry.sock;
        const ops = globalState().sock_ops;
        clearFdEntryFields(entry);
        unlockFdEntry(entry);
        if (sock) |sk| {
            if (ops) |o| o.close(sk);
        }
        return .SUCCESS;
    }
    defer unlockFdEntry(entry);
    dropReadStream(entry);
    if (!entry.is_preopen) {
        @"[resource-drop]descriptor"(entry.handle);
        clearFdEntryFields(entry);
    }
    return .SUCCESS;
}

pub fn fd_datasync(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .INVAL;
    dropReadStream(entry);
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.sync-data"(entry.handle, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn fd_fdstat_get(fd: wasi.fd_t, buf: *wasi.fdstat_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) {
        buf.* = .{
            .fs_filetype = stdStreamFiletype(fd),
            .fs_flags = .{ .APPEND = globalState().fd_table[@intCast(fd)].append },
            .fs_rights_base = if (fd == 0) .{ .FD_READ = true } else .{ .FD_WRITE = true },
            .fs_rights_inheriting = .{},
        };
        return .SUCCESS;
    }

    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) {
        const nonblocking = if (entry.sock) |sk| sk.nonblocking else false;
        buf.* = .{
            .fs_filetype = if (entry.kind == .tcp_socket) .SOCKET_STREAM else .SOCKET_DGRAM,
            .fs_flags = .{ .NONBLOCK = nonblocking },
            .fs_rights_base = .{
                .FD_READ = true,
                .FD_WRITE = true,
                .FD_FDSTAT_SET_FLAGS = true,
                .FD_FILESTAT_GET = true,
                .POLL_FD_READWRITE = true,
                .SOCK_SHUTDOWN = true,
                .SOCK_ACCEPT = entry.kind == .tcp_socket,
            },
            .fs_rights_inheriting = .{},
        };
        return .SUCCESS;
    }

    var type_ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.get-type"(entry.handle, &type_ret));
    if (type_ret[0] != 0) return descriptorResult20ToErrno(&type_ret);
    freeDescriptorTypePayload(type_ret[4..20]);
    const filetype = descriptorTypeToFiletype(type_ret[4]);

    var flags_ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.get-flags"(entry.handle, &flags_ret));
    if (flags_ret[0] != 0) return descriptorResult20ToErrno(&flags_ret);
    const dflags = flags_ret[4];

    const fs_flags: wasi.fdflags_t = .{
        .APPEND = entry.append,
        .DSYNC = (dflags & 8) != 0,
        .NONBLOCK = entry.nonblocking,
        .RSYNC = (dflags & 16) != 0,
        .SYNC = (dflags & 4) != 0,
    };

    var rights_base: wasi.rights_t = @bitCast(@as(u64, std.math.maxInt(u64)));
    if ((dflags & 1) == 0) {
        rights_base.FD_READ = false;
        rights_base.FD_READDIR = false;
    }
    if ((dflags & 2) == 0) rights_base.FD_WRITE = false;

    buf.* = .{
        .fs_filetype = filetype,
        .fs_flags = fs_flags,
        .fs_rights_base = rights_base,
        .fs_rights_inheriting = @bitCast(@as(u64, std.math.maxInt(u64))),
    };
    return .SUCCESS;
}

pub fn fd_fdstat_set_flags(fd: wasi.fd_t, flags: wasi.fdflags_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) {
        // Reading and writing would still wait.
        if (flags.NONBLOCK) return .OPNOTSUPP;
        // This makes no difference for a stream, but `fd_fdstat_get` reports it.
        globalState().fd_table[@intCast(fd)].append = flags.APPEND;
        return .SUCCESS;
    }
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) {
        if (entry.sock) |sk| sk.nonblocking = flags.NONBLOCK;
        return .SUCCESS;
    }
    entry.append = flags.APPEND;
    entry.nonblocking = flags.NONBLOCK;
    return .SUCCESS;
}

pub fn fd_fdstat_set_rights(fd: wasi.fd_t, fs_rights_base: wasi.rights_t, fs_rights_inheriting: wasi.rights_t) callconv(.c) wasi.errno_t {
    _ = fs_rights_base;
    _ = fs_rights_inheriting;
    if (isStdStream(fd)) return .SUCCESS;
    _ = getFdEntry(fd) orelse return .BADF;
    return .SUCCESS;
}

pub fn fd_filestat_get(fd: wasi.fd_t, buf: *wasi.filestat_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) {
        buf.* = .{
            .dev = 0,
            .ino = 0,
            .filetype = stdStreamFiletype(fd),
            .nlink = 1,
            .size = 0,
            .atim = 0,
            .mtim = 0,
            .ctim = 0,
        };
        return .SUCCESS;
    }

    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) {
        buf.* = .{
            .dev = 0,
            .ino = 0,
            .filetype = if (entry.kind == .tcp_socket) .SOCKET_STREAM else .SOCKET_DGRAM,
            .nlink = 1,
            .size = 0,
            .atim = 0,
            .mtim = 0,
            .ctim = 0,
        };
        return .SUCCESS;
    }
    var ret: [112]u8 align(8) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.stat"(entry.handle, &ret));
    if (ret[0] != 0) return descriptorStatResultToErrno(&ret);
    writeFilestatFromDescriptorStat(&ret, buf);
    var hash_ret: [24]u8 align(8) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.metadata-hash"(entry.handle, &hash_ret));
    if (hash_ret[0] == 0) {
        const lower = std.mem.readInt(u64, hash_ret[8..16], .little);
        buf.dev = filesystem_device;
        buf.ino = lower;
    } else {
        freeErrorCodePayload(hash_ret[8..24]);
    }
    return .SUCCESS;
}

pub fn fd_filestat_set_size(fd: wasi.fd_t, st_size: wasi.filesize_t) callconv(.c) wasi.errno_t {
    const entry = lockFd(fd) orelse return .BADF;
    defer unlockFdEntry(entry);
    if (entry.kind != .file) return .INVAL;
    invalidateAllReadStreams();
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.set-size"(entry.handle, st_size, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn fd_filestat_set_times(
    fd: wasi.fd_t,
    st_atim: wasi.timestamp_t,
    st_mtim: wasi.timestamp_t,
    fstflags: wasi.fstflags_t,
) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .INVAL;
    const ts = decodeFstTimestamps(st_atim, st_mtim, fstflags) orelse return .INVAL;
    var params: [56]u8 align(8) = packSetTimesParams(entry.handle, ts.atim, ts.mtim);
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.set-times"(&params, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn fd_pread(
    fd: wasi.fd_t,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    offset: wasi.filesize_t,
    nread: *usize,
) callconv(.c) wasi.errno_t {
    nread.* = 0;
    if (isStdStream(fd)) return .SPIPE;
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .SPIPE;

    var pair: [2]i32 = .{ 0, 0 };
    @"[method]descriptor.read-via-stream"(entry.handle, offset, &pair);
    const rx = pair[0];
    const fut_handle = pair[1];

    var total: usize = 0;
    var saw_dropped = false;
    outer: for (0..iovs_len) |i| {
        const iov = iovs[i];
        if (iov.len == 0) continue;

        var off: usize = 0;
        while (off < iov.len) {
            var rc = stream_u8.@"read-async"(rx, iov.base + off, iov.len - off);
            if (@as(u32, @truncate(rc)) == BLOCKED) {
                rc = waitReady(rx);
            }
            const status = rc & 0xf;
            const count: usize = @intCast(rc >> 4);
            off += count;
            total += count;
            if (status == 1) {
                saw_dropped = true;
                break :outer;
            }
            if (status == 2 or count == 0) {
                break :outer;
            }
        }
    }

    stream_u8.@"drop-readable"(rx);
    if (total == 0 and saw_dropped) {
        const err = awaitFsFuture(future_fs_read, fut_handle);
        if (err != .SUCCESS) return err;
    } else {
        future_fs_read.@"drop-readable"(fut_handle);
    }

    nread.* = total;
    return .SUCCESS;
}

pub fn fd_prestat_get(fd: wasi.fd_t, buf: *wasi.prestat_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    if (!entry.is_preopen) return .BADF;
    buf.* = .{
        .pr_type = .DIR,
        .u = .{
            .dir = .{
                .pr_name_len = entry.preopen_name_len,
            },
        },
    };
    return .SUCCESS;
}

pub fn fd_prestat_dir_name(fd: wasi.fd_t, path: [*]u8, path_len: usize) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    if (!entry.is_preopen) return .BADF;
    const copy_len = @min(path_len, entry.preopen_name_len);
    if (copy_len > 0) {
        @memcpy(path[0..copy_len], entry.preopen_name_ptr.?[0..copy_len]);
    }
    return .SUCCESS;
}

fn fdPwriteLocked(
    entry: *FdEntry,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    offset: wasi.filesize_t,
    nwritten: *usize,
) wasi.errno_t {
    invalidateReadStreamsForEntry(entry);

    const pair = stream_u8.new();
    const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
    const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));

    const fut_handle = @"[method]descriptor.write-via-stream"(entry.handle, rx, offset);
    const written = writeStreamU8Iovs(tx, iovs, iovs_len, waitReady);
    stream_u8.@"drop-writable"(tx);
    const err = awaitFsFuture(future_fs_write, fut_handle);
    nwritten.* = written;
    return err;
}

pub fn fd_pwrite(
    fd: wasi.fd_t,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    offset: wasi.filesize_t,
    nwritten: *usize,
) callconv(.c) wasi.errno_t {
    nwritten.* = 0;
    if (isStdStream(fd)) return .SPIPE;
    const entry = lockFd(fd) orelse return .BADF;
    defer unlockFdEntry(entry);
    if (entry.kind != .file) return .SPIPE;
    return fdPwriteLocked(entry, iovs, iovs_len, offset, nwritten);
}

pub fn fd_read(
    fd: wasi.fd_t,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    nread: *usize,
) callconv(.c) wasi.errno_t {
    nread.* = 0;
    if (fd == 0 and isStdStream(fd)) {
        for (0..iovs_len) |i| {
            const iov = iovs[i];
            if (iov.len == 0) continue;

            const peek = &globalState().stdin_peek;
            if (!lockWordInterruptible(&peek.lock)) return .INTR;
            defer unlockWord(&peek.lock);
            endAsyncPoll(&peek.poll);
            // The next read gets the input if this one is interrupted, as in `poll`.
            while (Interrupt.get() != null) {
                if (!peek.ready()) {
                    const waited = waitWaitableTimed(peek.stream, 0, null);
                    if (!waited.ready) return .INTR;
                    peek.finish(waited.payload);
                }
                if (peek.read(iov.base[0..iov.len], nread)) |err| return err;
            }
            if (peek.read_fn) |read| {
                if (read(peek, iov.base[0..iov.len], nread)) |err| return err;
            }

            var pair: [2]i32 = .{ 0, 0 };
            stdin_mod.@"read-via-stream"(&pair);
            const rx = pair[0];
            const fut_handle = pair[1];

            var rc = stream_u8.@"read-async"(rx, iov.base, iov.len);
            if (@as(u32, @truncate(rc)) == BLOCKED) {
                rc = waitReady(rx);
            }
            const status = rc & 0xf;
            const count: usize = @intCast(rc >> 4);
            stream_u8.@"drop-readable"(rx);

            if (count == 0 and status == 1) {
                const err = awaitCliFuture(future_stdin, fut_handle);
                if (err != .SUCCESS) return err;
            } else {
                future_stdin.@"drop-readable"(fut_handle);
            }

            nread.* = count;
            return .SUCCESS;
        }
        return .SUCCESS;
    }

    const entry = lockFd(fd) orelse return .BADF;
    if (entry.kind != .file) {
        const sock = entry.sock orelse {
            unlockFdEntry(entry);
            return .BADF;
        };
        const ops = globalState().sock_ops orelse {
            unlockFdEntry(entry);
            return .NOTSOCK;
        };
        sock.ref_count += 1;
        unlockFdEntry(entry);
        defer ops.release(sock);
        return ops.read(sock, iovs, iovs_len, nread);
    }
    defer unlockFdEntry(entry);
    if (entry.read_stream == 0 or entry.read_stream_offset != entry.position) {
        dropReadStream(entry);
        var pair: [2]i32 = .{ 0, 0 };
        @"[method]descriptor.read-via-stream"(entry.handle, entry.position, &pair);
        entry.read_stream = pair[0];
        entry.read_fut = pair[1];
        entry.read_stream_offset = entry.position;
    }

    var total: usize = 0;
    var saw_end = false;
    outer: for (0..iovs_len) |i| {
        const iov = iovs[i];
        if (iov.len == 0) continue;

        var off: usize = 0;
        while (off < iov.len) {
            var rc = stream_u8.@"read-async"(entry.read_stream, iov.base + off, iov.len - off);
            if (@as(u32, @truncate(rc)) == BLOCKED) {
                rc = waitReady(entry.read_stream);
            }
            const status = rc & 0xf;
            const count: usize = @intCast(rc >> 4);
            off += count;
            total += count;
            if (status == 1 or status == 2) {
                saw_end = true;
                break :outer;
            }
            if (count == 0) {
                break :outer;
            }
        }
    }

    entry.position += total;
    entry.read_stream_offset += total;

    if (saw_end) {
        if (total == 0 and entry.read_fut != 0) {
            const fut = entry.read_fut;
            entry.read_fut = 0;
            dropReadStream(entry);
            const err = awaitFsFuture(future_fs_read, fut);
            if (err != .SUCCESS) return err;
        } else {
            dropReadStream(entry);
        }
    }

    nread.* = total;
    return .SUCCESS;
}

pub fn fd_readdir(
    fd: wasi.fd_t,
    buf: [*]u8,
    buf_len: usize,
    cookie: wasi.dircookie_t,
    bufused: *usize,
) callconv(.c) wasi.errno_t {
    bufused.* = 0;
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .NOTDIR;

    var pair: [2]i32 = .{ 0, 0 };
    @"[method]descriptor.read-directory"(entry.handle, &pair);
    const dir_stream = pair[0];
    const fut_handle = pair[1];

    var idx: u64 = 0;
    var used: usize = 0;
    var saw_dropped_empty = false;

    while (true) {
        var dent: [1]CanonDirectoryEntry = undefined;
        var rc = stream_dir_entry.@"read-async"(dir_stream, &dent, 1);
        if (@as(u32, @truncate(rc)) == BLOCKED) {
            rc = waitReady(dir_stream);
        }
        const status = rc & 0xf;
        const count: usize = @intCast(rc >> 4);
        if (count == 0) {
            if (idx == 0 and status == 1) {
                saw_dropped_empty = true;
            }
            break;
        }

        const d = dent[0];
        const d_name_ptr = d.namePtrSlice();
        const d_name_len: usize = d.name_len;
        defer {
            if (d.dtype_disc == 7 and d.dtype_opt_tag != 0 and d.dtype_opt_len > 0) {
                freeGuestSlice(@ptrFromInt(d.dtype_opt_ptr), d.dtype_opt_len);
            }
            if (d_name_len > 0) {
                freeGuestSlice(d_name_ptr, d_name_len);
            }
        }

        if (idx < cookie) {
            idx += 1;
            if (status == 1 or status == 2) break;
            continue;
        }

        var d_ino: u64 = 0;
        if (!std.mem.eql(u8, d_name_ptr[0..d_name_len], "..")) {
            var hash_ret: [24]u8 align(8) = @splat(0);
            awaitAsyncCall(@"[method]descriptor.metadata-hash-at"(entry.handle, 0, d_name_ptr, d_name_len, &hash_ret));
            if (hash_ret[0] == 0) {
                d_ino = std.mem.readInt(u64, hash_ret[8..16], .little);
            } else {
                freeErrorCodePayload(hash_ret[8..24]);
            }
        }

        var dirent_bytes: [24]u8 = @splat(0);
        std.mem.writeInt(u64, dirent_bytes[0..8], idx + 1, .little);
        std.mem.writeInt(u64, dirent_bytes[8..16], d_ino, .little);
        std.mem.writeInt(u32, dirent_bytes[16..20], d.name_len, .little);
        dirent_bytes[20] = @backingInt(descriptorTypeToFiletype(d.dtype_disc));

        const copy_hdr = @min(dirent_bytes.len, buf_len - used);
        if (copy_hdr > 0) {
            @memcpy(buf[used..][0..copy_hdr], dirent_bytes[0..copy_hdr]);
            used += copy_hdr;
        }

        const copy_name = @min(d_name_len, buf_len - used);
        if (copy_name > 0) {
            @memcpy(buf[used..][0..copy_name], d_name_ptr[0..copy_name]);
            used += copy_name;
        }

        idx += 1;
        if (used == buf_len or status == 1 or status == 2) break;
    }

    stream_dir_entry.@"drop-readable"(dir_stream);
    if (saw_dropped_empty) {
        const err = awaitFsFuture(future_fs_readdir, fut_handle);
        if (err != .SUCCESS) return err;
    } else {
        future_fs_readdir.@"drop-readable"(fut_handle);
    }

    bufused.* = used;
    return .SUCCESS;
}

pub fn fd_renumber(from: wasi.fd_t, to: wasi.fd_t) callconv(.c) wasi.errno_t {
    if (from == to) {
        if (isStdStream(from)) return .SUCCESS;
        _ = getFdEntry(from) orelse return .BADF;
        return .SUCCESS;
    }
    if (from < 0 or to < 0) return .BADF;
    const from_idx: usize = @intCast(from);
    const to_idx: usize = @intCast(to);
    initPreopens();
    const s = globalState();
    const from_entry = fdSlot(from_idx) orelse return .BADF;
    const to_entry = fdSlot(to_idx) orelse return .BADF;
    // Lock in index order to avoid deadlock with concurrent renumber.
    const first_entry, const second_entry = if (from_idx < to_idx) .{ from_entry, to_entry } else .{ to_entry, from_entry };
    var replaced_sock: ?*SocketState = null;
    var replaced_stdin = false;
    {
        lockFdEntry(first_entry);
        defer unlockFdEntry(first_entry);
        lockFdEntry(second_entry);
        defer unlockFdEntry(second_entry);

        if (!from_entry.in_use) return .BADF;
        if (from_entry.is_preopen or to_entry.is_preopen) return .OPNOTSUPP;

        if (from_entry.kind == .file) dropReadStream(from_entry);
        if (to_entry.in_use) {
            if (to_entry.kind == .file) {
                dropReadStream(to_entry);
                @"[resource-drop]descriptor"(to_entry.handle);
            } else {
                replaced_sock = to_entry.sock;
            }
        }

        const saved_to_lock = to_entry.lock;
        to_entry.* = from_entry.*;
        to_entry.lock = saved_to_lock;
        clearFdEntryFields(from_entry);
        if (isStdStream(to)) {
            s.closed_streams[to_idx] = true;
            replaced_stdin = to == 0;
        }
    }
    if (replaced_sock) |sk| {
        if (s.sock_ops) |o| o.close(sk);
    }
    if (replaced_stdin) discardStdinPeek();
    return .SUCCESS;
}

pub fn fd_seek(
    fd: wasi.fd_t,
    offset: wasi.filedelta_t,
    whence: wasi.whence_t,
    newoffset: *wasi.filesize_t,
) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) return .SPIPE;
    const entry = lockFd(fd) orelse return .BADF;
    defer unlockFdEntry(entry);
    if (entry.kind != .file) return .SPIPE;

    const base: i64 = switch (whence) {
        .SET => 0,
        .CUR => @intCast(entry.position),
        .END => blk: {
            if (builtin.os.tag != .wasip3) return .NOSYS;
            var stat_ret: [112]u8 align(8) = @splat(0);
            awaitAsyncCall(@"[method]descriptor.stat"(entry.handle, &stat_ret));
            if (stat_ret[0] != 0) return descriptorStatResultToErrno(&stat_ret);
            freeDescriptorTypePayload(stat_ret[8..24]);
            break :blk @intCast(std.mem.readInt(u64, stat_ret[32..40], .little));
        },
    };

    const target = std.math.add(i64, base, offset) catch return .OVERFLOW;
    if (target < 0) return .INVAL;
    const new_pos: u64 = @intCast(target);
    if (new_pos != entry.position) {
        dropReadStream(entry);
        entry.position = new_pos;
    }
    newoffset.* = entry.position;
    return .SUCCESS;
}

pub fn fd_sync(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .INVAL;
    dropReadStream(entry);
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.sync"(entry.handle, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn fd_tell(fd: wasi.fd_t, newoffset: *wasi.filesize_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) return .SPIPE;
    const entry = getFdEntry(fd) orelse return .BADF;
    if (entry.kind != .file) return .SPIPE;
    newoffset.* = entry.position;
    return .SUCCESS;
}

pub fn fd_write(
    fd: wasi.fd_t,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    nwritten: *usize,
) callconv(.c) wasi.errno_t {
    nwritten.* = 0;
    if (fd != 0 and isStdStream(fd)) {
        if (Interrupt.is_supported) return if (fd == 1)
            globalState().outputs[0].write(future_stdout, stdout_mod.@"write-via-stream", iovs, iovs_len, nwritten)
        else
            globalState().outputs[1].write(future_stderr, stderr_mod.@"write-via-stream", iovs, iovs_len, nwritten);

        const pair = stream_u8.new();
        const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
        const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));

        const fut_handle = if (fd == 1)
            stdout_mod.@"write-via-stream"(rx)
        else
            stderr_mod.@"write-via-stream"(rx);

        const written = writeStreamU8Iovs(tx, iovs, iovs_len, waitReady);
        stream_u8.@"drop-writable"(tx);

        const err = if (fd == 1)
            awaitCliFuture(future_stdout, fut_handle)
        else
            awaitCliFuture(future_stderr, fut_handle);

        nwritten.* = written;
        return err;
    }

    const entry = lockFd(fd) orelse return .BADF;
    if (entry.kind != .file) {
        const sock = entry.sock orelse {
            unlockFdEntry(entry);
            return .BADF;
        };
        const ops = globalState().sock_ops orelse {
            unlockFdEntry(entry);
            return .NOTSOCK;
        };
        sock.ref_count += 1;
        unlockFdEntry(entry);
        defer ops.release(sock);
        return ops.write(sock, iovs, iovs_len, nwritten);
    }
    defer unlockFdEntry(entry);
    invalidateReadStreamsForEntry(entry);
    if (entry.append) {
        const pair = stream_u8.new();
        const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
        const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));

        const fut_handle = @"[method]descriptor.append-via-stream"(entry.handle, rx);
        const written = writeStreamU8Iovs(tx, iovs, iovs_len, waitReady);
        stream_u8.@"drop-writable"(tx);
        const err = awaitFsFuture(future_fs_append, fut_handle);
        nwritten.* = written;
        if (err == .SUCCESS) {
            var stat_ret: [112]u8 align(8) = @splat(0);
            awaitAsyncCall(@"[method]descriptor.stat"(entry.handle, &stat_ret));
            if (stat_ret[0] == 0) {
                freeDescriptorTypePayload(stat_ret[8..24]);
                entry.position = std.mem.readInt(u64, stat_ret[32..40], .little);
            } else {
                freeErrorCodePayload(stat_ret[8..24]);
                entry.position += written;
            }
        }
        return err;
    }

    const err = fdPwriteLocked(entry, iovs, iovs_len, entry.position, nwritten);
    if (err == .SUCCESS) {
        entry.position += nwritten.*;
    }
    return err;
}

pub fn path_create_directory(fd: wasi.fd_t, path: [*]const u8, path_len: usize) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    if (resolved.path_len == 1 and resolved.path[0] == '.') return .EXIST;
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.create-directory-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn path_filestat_get(
    fd: wasi.fd_t,
    flags: wasi.lookupflags_t,
    path: [*]const u8,
    path_len: usize,
    buf: *wasi.filestat_t,
) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    const path_flags = translateLookupFlags(flags);
    var ret: [112]u8 align(8) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.stat-at"(resolved.entry.handle, path_flags, resolved.path, resolved.path_len, &ret));
    if (ret[0] != 0) return descriptorStatResultToErrno(&ret);
    writeFilestatFromDescriptorStat(&ret, buf);
    var hash_ret: [24]u8 align(8) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.metadata-hash-at"(resolved.entry.handle, path_flags, resolved.path, resolved.path_len, &hash_ret));
    if (hash_ret[0] == 0) {
        const lower = std.mem.readInt(u64, hash_ret[8..16], .little);
        buf.dev = filesystem_device;
        buf.ino = lower;
    } else {
        freeErrorCodePayload(hash_ret[8..24]);
    }
    return .SUCCESS;
}

pub fn path_filestat_set_times(
    fd: wasi.fd_t,
    flags: wasi.lookupflags_t,
    path: [*]const u8,
    path_len: usize,
    st_atim: wasi.timestamp_t,
    st_mtim: wasi.timestamp_t,
    fstflags: wasi.fstflags_t,
) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    const ts = decodeFstTimestamps(st_atim, st_mtim, fstflags) orelse return .INVAL;
    const path_flags = translateLookupFlags(flags);
    var params: [64]u8 align(8) = packSetTimesAtParams(
        resolved.entry.handle,
        path_flags,
        @intFromPtr(resolved.path),
        resolved.path_len,
        ts.atim,
        ts.mtim,
    );
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.set-times-at"(&params, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn path_link(
    old_fd: wasi.fd_t,
    old_flags: wasi.lookupflags_t,
    old_path: [*]const u8,
    old_path_len: usize,
    new_fd: wasi.fd_t,
    new_path: [*]const u8,
    new_path_len: usize,
) callconv(.c) wasi.errno_t {
    const old_resolved = resolvePathEntry(old_fd, old_path, old_path_len) orelse return .BADF;
    const new_resolved = resolvePathEntry(new_fd, new_path, new_path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(old_path[0..old_path_len])) return .ILSEQ;
    if (!std.unicode.utf8ValidateSlice(new_path[0..new_path_len])) return .ILSEQ;
    const path_flags = translateLookupFlags(old_flags);
    var params: [28]u8 align(4) = packLinkAtParams(
        old_resolved.entry.handle,
        path_flags,
        @intFromPtr(old_resolved.path),
        old_resolved.path_len,
        new_resolved.entry.handle,
        @intFromPtr(new_resolved.path),
        new_resolved.path_len,
    );
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.link-at"(&params, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn path_open(
    dirfd: wasi.fd_t,
    dirflags: wasi.lookupflags_t,
    path: [*]const u8,
    path_len: usize,
    oflags: wasi.oflags_t,
    fs_rights_base: wasi.rights_t,
    fs_rights_inheriting: wasi.rights_t,
    fs_flags: wasi.fdflags_t,
    fd: *wasi.fd_t,
) callconv(.c) wasi.errno_t {
    _ = fs_rights_inheriting;
    const resolved = resolvePathEntry(dirfd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    const slot_idx = allocUserFdSlot() orelse return .MFILE;
    var published = false;
    defer if (!published) releaseUserFdSlot(slot_idx);

    const path_flags = translateLookupFlags(dirflags);
    const open_flags = translateOpenFlags(oflags);
    const desc_flags = translateDescriptorFlags(fs_rights_base, oflags, fs_flags);

    var params: [20]u8 align(4) = packOpenAtParams(
        resolved.entry.handle,
        path_flags,
        @intFromPtr(resolved.path),
        resolved.path_len,
        open_flags,
        desc_flags,
    );
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.open-at"(&params, &ret));
    if (ret[0] != 0 and (desc_flags & 32) != 0) {
        freeErrorCodePayload(ret[4..20]);
        var fallback_flags = desc_flags & ~@as(u32, 32);
        if (fallback_flags == 0) fallback_flags = 1;
        params = packOpenAtParams(
            resolved.entry.handle,
            path_flags,
            @intFromPtr(resolved.path),
            resolved.path_len,
            open_flags,
            fallback_flags,
        );
        ret = @splat(0);
        awaitAsyncCall(@"[method]descriptor.open-at"(&params, &ret));
    }
    if (ret[0] != 0) return descriptorResult20ToErrno(&ret);

    const new_handle = std.mem.readInt(i32, ret[4..8], .little);
    const entry = fdSlot(slot_idx).?;
    lockFdEntry(entry);
    entry.in_use = true;
    entry.reserved = false;
    entry.is_preopen = false;
    entry.append = fs_flags.APPEND;
    entry.nonblocking = fs_flags.NONBLOCK;
    entry.kind = .file;
    entry.handle = new_handle;
    entry.position = 0;
    entry.sock = null;
    unlockFdEntry(entry);
    published = true;
    fd.* = @intCast(slot_idx);
    return .SUCCESS;
}

pub fn path_readlink(
    fd: wasi.fd_t,
    path: [*]const u8,
    path_len: usize,
    buf: [*]u8,
    buf_len: usize,
    bufused: *usize,
) callconv(.c) wasi.errno_t {
    bufused.* = 0;
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.readlink-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret));
    if (ret[0] != 0) return descriptorResult20ToErrno(&ret);

    const ptr_addr: usize = std.mem.readInt(u32, ret[4..8], .little);
    const len: usize = std.mem.readInt(u32, ret[8..12], .little);
    const copy_len = @min(len, buf_len);
    if (copy_len > 0) {
        const ptr: [*]const u8 = @ptrFromInt(ptr_addr);
        @memcpy(buf[0..copy_len], ptr[0..copy_len]);
    }
    if (len > 0) {
        freeGuestSlice(@ptrFromInt(ptr_addr), len);
    }
    bufused.* = copy_len;
    return .SUCCESS;
}

pub fn path_remove_directory(fd: wasi.fd_t, path: [*]const u8, path_len: usize) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.remove-directory-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn path_rename(
    old_fd: wasi.fd_t,
    old_path: [*]const u8,
    old_path_len: usize,
    new_fd: wasi.fd_t,
    new_path: [*]const u8,
    new_path_len: usize,
) callconv(.c) wasi.errno_t {
    const old_resolved = resolvePathEntry(old_fd, old_path, old_path_len) orelse return .BADF;
    const new_resolved = resolvePathEntry(new_fd, new_path, new_path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(old_path[0..old_path_len])) return .ILSEQ;
    if (!std.unicode.utf8ValidateSlice(new_path[0..new_path_len])) return .ILSEQ;
    var params: [24]u8 align(4) = packRenameAtParams(
        old_resolved.entry.handle,
        @intFromPtr(old_resolved.path),
        old_resolved.path_len,
        new_resolved.entry.handle,
        @intFromPtr(new_resolved.path),
        new_resolved.path_len,
    );
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.rename-at"(&params, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn path_symlink(
    old_path: [*]const u8,
    old_path_len: usize,
    fd: wasi.fd_t,
    new_path: [*]const u8,
    new_path_len: usize,
) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, new_path, new_path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(old_path[0..old_path_len])) return .ILSEQ;
    if (!std.unicode.utf8ValidateSlice(new_path[0..new_path_len])) return .ILSEQ;
    var params: [20]u8 align(4) = packSymlinkAtParams(
        resolved.entry.handle,
        @intFromPtr(old_path),
        old_path_len,
        @intFromPtr(resolved.path),
        resolved.path_len,
    );
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.symlink-at"(&params, &ret));
    return descriptorResult20ToErrno(&ret);
}

pub fn path_unlink_file(fd: wasi.fd_t, path: [*]const u8, path_len: usize) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    var ret: [20]u8 align(4) = @splat(0);
    awaitAsyncCall(@"[method]descriptor.unlink-file-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret));
    return descriptorResult20ToErrno(&ret);
}

fn pollOneoffNoSockets(
    in: *const wasi.subscription_t,
    out: *wasi.event_t,
    nsubscriptions: usize,
    nevents: *usize,
) wasi.errno_t {
    const subs: [*]const wasi.subscription_t = @ptrCast(in);
    const events: [*]wasi.event_t = @ptrCast(out);

    var out_idx: usize = 0;
    var has_fd_ready = false;
    var has_clock = false;
    var has_zero_clock = false;
    var has_stdin = false;

    for (0..nsubscriptions) |i| {
        const sub = subs[i];
        switch (sub.u.tag) {
            .CLOCK => {
                has_clock = true;
                const cs = sub.u.u.clock;
                if (clockRelativeTimeoutNs(cs.id, cs.timeout, (cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0) == 0) {
                    has_zero_clock = true;
                }
            },
            .FD_READ, .FD_WRITE => {
                if (isStdinRead(sub) and isStdStream(0)) {
                    has_stdin = true;
                    continue;
                }
                const fd = if (sub.u.tag == .FD_READ) sub.u.u.fd_read.fd else sub.u.u.fd_write.fd;
                const ev = evalNonSocketFdPoll(sub.userdata, sub.u.tag, fd) orelse continue;
                events[out_idx] = ev;
                out_idx += 1;
                has_fd_ready = true;
            },
        }
    }

    const peek = &globalState().stdin_peek;
    const poll_now = has_fd_ready or has_zero_clock;
    const has_stdin_lock = has_stdin and lockForPoll(&peek.lock, has_clock or poll_now);
    defer if (has_stdin_lock) unlockWord(&peek.lock);
    if (has_stdin_lock) endAsyncPoll(&peek.poll);
    var stdin_ready = has_stdin_lock and peek.ready();
    if (has_stdin_lock and !stdin_ready and poll_now) {
        const polled = pollWaitableOnce(peek.stream);
        if (polled.ready) peek.finish(polled.payload);
        stdin_ready = polled.ready;
    }

    if (poll_now or stdin_ready) {
        for (0..nsubscriptions) |i| {
            const sub = subs[i];
            if (stdin_ready and isStdinRead(sub)) {
                events[out_idx] = peek.event(sub.userdata);
                out_idx += 1;
            }
            if (sub.u.tag == .CLOCK) {
                const cs = sub.u.u.clock;
                if (clockRelativeTimeoutNs(cs.id, cs.timeout, (cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0) == 0) {
                    events[out_idx] = .{
                        .userdata = sub.userdata,
                        .@"error" = .SUCCESS,
                        .type = .CLOCK,
                        .fd_readwrite = .{ .nbytes = 0, .flags = 0 },
                    };
                    out_idx += 1;
                }
            }
        }
        nevents.* = out_idx;
        return .SUCCESS;
    }

    // Find the earliest deadline and wait once.
    var best_idx: ?usize = null;
    var best_ns: u64 = std.math.maxInt(u64);
    for (0..nsubscriptions) |i| {
        if (subs[i].u.tag != .CLOCK) continue;
        const cs = subs[i].u.u.clock;
        const ns = clockRelativeTimeoutNs(cs.id, cs.timeout, (cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0);
        if (best_idx == null or ns < best_ns) {
            best_ns = ns;
            best_idx = i;
        }
    }
    if (has_stdin_lock) {
        // 0 would wait without a limit, but a deadline can be over by now.
        const waited = waitWaitableTimed(peek.stream, if (best_idx == null) 0 else @max(best_ns, 1), null);
        if (waited.ready) {
            peek.finish(waited.payload);
            for (subs[0..nsubscriptions]) |sub| {
                if (!isStdinRead(sub)) continue;
                events[out_idx] = peek.event(sub.userdata);
                out_idx += 1;
            }
            nevents.* = out_idx;
            return .SUCCESS;
        }
    }
    const best_sub = subs[best_idx orelse return pollNothing(subs, nsubscriptions, events, nevents)];
    if (!has_stdin_lock) {
        const best_cs = best_sub.u.u.clock;
        const is_abstime = (best_cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0;
        waitClock(best_cs.id, best_cs.timeout, is_abstime);
    }

    events[0] = .{
        .userdata = best_sub.userdata,
        .@"error" = .SUCCESS,
        .type = .CLOCK,
        .fd_readwrite = .{ .nbytes = 0, .flags = 0 },
    };
    nevents.* = 1;
    return .SUCCESS;
}

/// Whether this is for standard input, unless `isStdStream` says that something has replaced it. Another thread can
/// do that during a poll.
fn isStdinRead(sub: wasi.subscription_t) bool {
    return sub.u.tag == .FD_READ and sub.u.u.fd_read.fd == 0;
}

/// Without the lock, another thread reads or polls. It gets the input, so this poll can ignore standard
/// input. But a poll without a limit might miss later input, so it has to wait for the lock.
fn lockForPoll(word: *u32, has_limit: bool) bool {
    if (has_limit) return tryLockWord(word);
    lockWord(word);
    return true;
}

/// Reports an error, because a poll without a clock would never end if no descriptor can become ready.
fn pollNothing(
    subs: [*]const wasi.subscription_t,
    nsubscriptions: usize,
    events: [*]wasi.event_t,
    nevents: *usize,
) wasi.errno_t {
    for (subs[0..nsubscriptions], events) |sub, *event| {
        event.* = .{
            .userdata = sub.userdata,
            .@"error" = .INVAL,
            .type = sub.u.tag,
            .fd_readwrite = .{ .nbytes = 0, .flags = 0 },
        };
    }
    nevents.* = nsubscriptions;
    return .SUCCESS;
}

fn clockRelativeTimeoutNs(clock_id: wasi.clockid_t, timeout: u64, is_abstime: bool) u64 {
    if (!is_abstime) return timeout;
    var now_ns: u64 = 0;
    if (clock_id == .MONOTONIC) {
        now_ns = if (builtin.os.tag == .wasip3) monotonic_clock.now() else 0;
    } else if (clock_id == .REALTIME) {
        if (builtin.os.tag == .wasip3) {
            var inst: CanonInstant = .{ .seconds = 0, .nanoseconds = 0 };
            system_clock.now(&inst);
            const sec: u64 = if (inst.seconds < 0) 0 else @intCast(inst.seconds);
            now_ns = sec *| std.time.ns_per_s +| inst.nanoseconds;
        }
    }
    return if (timeout <= now_ns) 0 else timeout - now_ns;
}

/// Returns null if the descriptor can never become ready.
fn evalNonSocketFdPoll(userdata: wasi.userdata_t, tag: wasi.eventtype_t, fd: wasi.fd_t) ?wasi.event_t {
    if (isStdStream(fd)) {
        // Reading from standard input is handled by the caller.
        if (fd == 0 or tag == .FD_READ) return null;
        return .{ .userdata = userdata, .@"error" = .SUCCESS, .type = tag, .fd_readwrite = .{ .nbytes = 4096, .flags = 0 } };
    }
    const entry = getFdEntry(fd) orelse {
        return .{ .userdata = userdata, .@"error" = .BADF, .type = tag, .fd_readwrite = .{ .nbytes = 0, .flags = 0 } };
    };
    if (entry.kind == .file) {
        // POSIX: regular files are always immediately ready for read and write.
        return .{ .userdata = userdata, .@"error" = .SUCCESS, .type = tag, .fd_readwrite = .{ .nbytes = 4096, .flags = 0 } };
    }
    return .{ .userdata = userdata, .@"error" = .OPNOTSUPP, .type = tag, .fd_readwrite = .{ .nbytes = 0, .flags = 0 } };
}

pub fn poll_oneoff(
    in: *const wasi.subscription_t,
    out: *wasi.event_t,
    nsubscriptions: usize,
    nevents: *usize,
) callconv(.c) wasi.errno_t {
    nevents.* = 0;
    if (nsubscriptions == 0) return .SUCCESS;

    if (globalState().sock_ops) |ops| {
        const subs: [*]const wasi.subscription_t = @ptrCast(in);
        for (0..nsubscriptions) |i| {
            if (subs[i].u.tag != .CLOCK or globalState().poll_waitables != null) {
                return ops.poll(in, out, nsubscriptions, nevents);
            }
        }
    }

    return pollOneoffNoSockets(in, out, nsubscriptions, nevents);
}

pub fn proc_exit(rval: wasi.exitcode_t) callconv(.c) noreturn {
    finishOutputs();
    @"exit-with-code"(@intCast(rval & 0xff));
}

pub fn random_get(buf: [*]u8, buf_len: usize) callconv(.c) wasi.errno_t {
    var offset: usize = 0;
    while (offset + 8 <= buf_len) : (offset += 8) {
        const val = @"get-random-u64"();
        std.mem.writeInt(u64, buf[offset..][0..8], val, .little);
    }
    if (offset < buf_len) {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, @"get-random-u64"(), .little);
        const rem = buf_len - offset;
        @memcpy(buf[offset..][0..rem], tmp[0..rem]);
    }
    return .SUCCESS;
}

pub fn sched_yield() callconv(.c) wasi.errno_t {
    _ = threadYield();
    return .SUCCESS;
}

pub fn sock_accept(sock: wasi.fd_t, flags: wasi.fdflags_t, fd: *wasi.fd_t) callconv(.c) wasi.errno_t {
    const acq = acquireSocket(sock);
    const sk = acq.sock orelse return acq.err;
    const ops = globalState().sock_ops orelse return .NOTSOCK;
    defer ops.release(sk);
    return ops.accept(sk, flags, fd);
}

pub fn sock_recv(
    sock: wasi.fd_t,
    ri_data: [*]wasi.iovec_t,
    ri_data_len: usize,
    ri_flags: wasi.riflags_t,
    ro_datalen: *usize,
    ro_flags: *wasi.roflags_t,
) callconv(.c) wasi.errno_t {
    ro_datalen.* = 0;
    ro_flags.* = 0;
    const acq = acquireSocket(sock);
    const sk = acq.sock orelse return acq.err;
    const ops = globalState().sock_ops orelse return .NOTSOCK;
    defer ops.release(sk);
    return ops.recv(sk, ri_data, ri_data_len, ri_flags, ro_datalen, ro_flags);
}

pub fn sock_send(
    sock: wasi.fd_t,
    si_data: [*]const wasi.ciovec_t,
    si_data_len: usize,
    si_flags: wasi.siflags_t,
    so_datalen: *usize,
) callconv(.c) wasi.errno_t {
    so_datalen.* = 0;
    const acq = acquireSocket(sock);
    const sk = acq.sock orelse return acq.err;
    const ops = globalState().sock_ops orelse return .NOTSOCK;
    defer ops.release(sk);
    return ops.send(sk, si_data, si_data_len, si_flags, so_datalen);
}

pub fn sock_shutdown(sock: wasi.fd_t, how: wasi.sdflags_t) callconv(.c) wasi.errno_t {
    const acq = acquireSocket(sock);
    const sk = acq.sock orelse return acq.err;
    const ops = globalState().sock_ops orelse return .NOTSOCK;
    defer ops.release(sk);
    return ops.shutdown(sk, how);
}

// ============================================================================
// WASI Sockets 0.3.0 Runtime Implementation (lazily activated via sockCreate)
// ============================================================================

const sock_ops_impl: SockOps = .{
    .release = sockRelease,
    .close = sockClose,
    .read = sockReadV,
    .write = sockWriteV,
    .accept = sockAcceptP1,
    .recv = sockRecvP1,
    .send = sockSendP1,
    .shutdown = sockShutdownState,
    .poll = sockPollOneoff,
};

fn sockDestroy(sock: *SocketState) void {
    if (sock.connect_subtask >= 0) {
        if (builtin.os.tag == .wasip3) {
            const crc: u32 = @bitCast(subtaskCancel(sock.connect_subtask));
            subtask.drop(sock.connect_subtask);
            if ((crc & 0xf) == 2 and sock.connect_ret[0] != 0) {
                freeSocketErrorPayload(sock.connect_ret[4..20]);
            }
        }
        sock.connect_subtask = -1;
    }
    if (sock.pending_accept_handle >= 0) {
        if (builtin.os.tag == .wasip3) sockets_types.@"[resource-drop]tcp-socket"(sock.pending_accept_handle);
        sock.pending_accept_handle = -1;
    }
    if (sock.listen_stream >= 0) {
        if (builtin.os.tag == .wasip3) stream_tcp_socket.@"drop-readable"(sock.listen_stream);
        sock.listen_stream = -1;
    }
    if (sock.send_stream >= 0) {
        if (builtin.os.tag == .wasip3) stream_u8.@"drop-writable"(sock.send_stream);
        sock.send_stream = -1;
    }
    if (sock.send_fut >= 0) {
        if (builtin.os.tag == .wasip3) future_tcp_send.@"drop-readable"(sock.send_fut);
        sock.send_fut = -1;
    }
    if (sock.recv_stream >= 0) {
        if (builtin.os.tag == .wasip3) stream_u8.@"drop-readable"(sock.recv_stream);
        sock.recv_stream = -1;
    }
    if (sock.recv_fut >= 0) {
        if (builtin.os.tag == .wasip3) future_tcp_recv.@"drop-readable"(sock.recv_fut);
        sock.recv_fut = -1;
    }
    if (sock.has_pending_udp) {
        if (sock.pending_udp_len > 0) {
            freeGuestSlice(@ptrFromInt(sock.pending_udp_ptr), sock.pending_udp_len);
        }
        sock.has_pending_udp = false;
        sock.pending_udp_ptr = 0;
        sock.pending_udp_len = 0;
    }
    if (sock.handle >= 0) {
        if (builtin.os.tag == .wasip3) {
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[resource-drop]tcp-socket"(sock.handle);
            } else {
                sockets_types.@"[resource-drop]udp-socket"(sock.handle);
            }
        }
        sock.handle = -1;
    }
    if (comptime builtin.cpu.arch.isWasm()) {
        std.heap.wasm_allocator.destroy(sock);
    }
}

fn sockRelease(sock: *SocketState) callconv(.c) void {
    if (sock.ref_count > 1) {
        sock.ref_count -= 1;
        return;
    }
    sock.ref_count = 0;
    sockDestroy(sock);
}

fn sockClose(sock: *SocketState) callconv(.c) void {
    sock.closing = true;
    endAsyncPoll(&sock.rd_poll);
    endAsyncPoll(&sock.wr_poll);
    sockRelease(sock);
}

fn awaitSocketFuture(comptime Fut: type, fut_handle: i32) wasi.errno_t {
    var fut_ret: [20]u8 align(4) = @splat(0);
    var frc = Fut.@"read-async"(fut_handle, &fut_ret);
    if (frc == BLOCKED) {
        frc = waitReady(fut_handle);
    }
    Fut.@"drop-readable"(fut_handle);
    return socketResult20ToErrno(&fut_ret);
}

fn signalWakeFuture(slot: *i32) void {
    const tx = slot.*;
    if (tx >= 0) {
        slot.* = -1;
        const dummy: u8 = 0;
        _ = future_u8.@"write-async"(tx, &dummy);
    }
}

fn waitWaitableTimed(handle: i32, timeout_ns: u64, wake_slot: ?*i32) struct { ready: bool, payload: u32 } {
    if (Interrupt.isRequested()) return .{ .ready = false, .payload = 0 };
    const slot = Interrupt.startWait(wake_slot);
    defer Interrupt.endWait();
    const use_wake = slot != null and globalState().fd_lock_wait_fn != null;
    if (timeout_ns == 0 and !use_wake) {
        return .{ .ready = true, .payload = waitReady(handle) };
    }

    var clock_subtask: i32 = -1;
    if (timeout_ns > 0) {
        const clock_cs = @"wait-for"(timeout_ns);
        const clock_u: u32 = @bitCast(clock_cs);
        if ((clock_u & 0xf) == 2) return .{ .ready = false, .payload = 0 };
        clock_subtask = @intCast(clock_u >> 4);
    }

    var wake_rx: i32 = -1;
    var wake_tx: i32 = -1;
    var wake_byte: u8 = 0;
    if (use_wake) {
        const pair = future_u8.new();
        wake_rx = @bitCast(@as(u32, @truncate(pair)));
        wake_tx = @bitCast(@as(u32, @truncate(pair >> 32)));
        const rrc = future_u8.@"read-async"(wake_rx, &wake_byte);
        if (rrc != BLOCKED) {
            if (clock_subtask >= 0) {
                _ = subtaskCancel(clock_subtask);
                subtask.drop(clock_subtask);
            }
            future_u8.@"drop-readable"(wake_rx);
            if ((rrc & 0xf) != 0) {
                const dummy: u8 = 0;
                _ = future_u8.@"write-async"(wake_tx, &dummy);
            }
            future_u8.@"drop-writable"(wake_tx);
            return .{ .ready = false, .payload = 0 };
        }
        slot.?.* = wake_tx;
    }

    const active_task = getActiveTask();
    const ws = waitable_set.new();
    waitable.join(handle, ws);
    if (clock_subtask >= 0) waitable.join(clock_subtask, ws);
    if (wake_rx >= 0) waitable.join(wake_rx, ws);

    var payload: [2]i32 = .{ 0, 0 };
    var ready = false;
    var woke_by_signal = false;
    var clock_done = false;
    while (true) {
        var ev: i32 = 0;
        if (active_task) |task| {
            const prev_ws = task.waitable_set;
            task.waitable_set = ws;
            task.suspendTask();
            defer {
                task.resumeTask();
                task.waitable_set = prev_ws;
            }
            ev = waitableSetWait(ws, &payload);
        } else {
            ev = waitableSetWait(ws, &payload);
        }
        if (ev == 0) continue;
        if (payload[0] == handle) {
            ready = true;
            break;
        }
        if (wake_rx >= 0 and ev == @backingInt(EventCode.future_read) and payload[0] == wake_rx) {
            woke_by_signal = true;
            break;
        }
        if (clock_subtask >= 0 and ev == @backingInt(EventCode.subtask) and payload[0] == clock_subtask and (@as(u32, @bitCast(payload[1])) & 0xf) == 2) {
            clock_done = true;
            break;
        }
    }

    waitable.join(handle, 0);
    if (clock_subtask >= 0) waitable.join(clock_subtask, 0);
    if (wake_rx >= 0) waitable.join(wake_rx, 0);

    if (clock_subtask >= 0) {
        if (!clock_done) _ = subtaskCancel(clock_subtask);
        subtask.drop(clock_subtask);
    }
    if (wake_rx >= 0) {
        if (slot.?.* == wake_tx) slot.?.* = -1;
        var signal_consumed = woke_by_signal;
        if (!woke_by_signal) {
            const crc = futureU8CancelRead(wake_rx);
            if ((crc & 0xf) == 0) signal_consumed = true;
        }
        future_u8.@"drop-readable"(wake_rx);
        if (!signal_consumed) {
            const dummy: u8 = 0;
            _ = future_u8.@"write-async"(wake_tx, &dummy);
        }
        future_u8.@"drop-writable"(wake_tx);
    }
    waitable_set.drop(ws);
    return .{ .ready = ready, .payload = @bitCast(payload[1]) };
}

fn pollWaitableOnce(handle: i32) struct { ready: bool, payload: u32 } {
    const ws = waitable_set.new();
    waitable.join(handle, ws);
    var payload: [2]i32 = .{ 0, 0 };
    var ready = false;
    while (true) {
        const ev = waitableSetPoll(ws, &payload);
        if (ev == 0) break;
        if (payload[0] == handle) {
            if (ev == @backingInt(EventCode.subtask) and (@as(u32, @bitCast(payload[1])) & 0xf) != 2) {
                continue;
            }
            ready = true;
            break;
        }
    }
    waitable.join(handle, 0);
    waitable_set.drop(ws);
    return .{ .ready = ready, .payload = @bitCast(payload[1]) };
}

fn awaitSubtaskTimed(callstatus: i32, nonblocking: bool, timeout_ns: u64, wake_slot: ?*i32) bool {
    const ustatus: u32 = @bitCast(callstatus);
    if ((ustatus & 0xf) == 2) return true;
    const sub_h: i32 = @intCast(ustatus >> 4);

    if (nonblocking or Interrupt.isRequested()) {
        const polled = pollWaitableOnce(sub_h);
        if (polled.ready) {
            subtask.drop(sub_h);
            return true;
        }
        const crc: u32 = @bitCast(subtaskCancel(sub_h));
        subtask.drop(sub_h);
        return (crc & 0xf) == 2;
    }

    const slot = Interrupt.startWait(wake_slot);
    defer Interrupt.endWait();
    const use_wake = slot != null and globalState().fd_lock_wait_fn != null;
    if (timeout_ns == 0 and !use_wake) {
        awaitAsyncCall(callstatus);
        return true;
    }

    var clock_subtask: i32 = -1;
    if (timeout_ns > 0) {
        const clock_cs = @"wait-for"(timeout_ns);
        const clock_u: u32 = @bitCast(clock_cs);
        if ((clock_u & 0xf) == 2) {
            const crc: u32 = @bitCast(subtaskCancel(sub_h));
            subtask.drop(sub_h);
            return (crc & 0xf) == 2;
        }
        clock_subtask = @intCast(clock_u >> 4);
    }

    var wake_rx: i32 = -1;
    var wake_tx: i32 = -1;
    var wake_byte: u8 = 0;
    if (use_wake) {
        const pair = future_u8.new();
        wake_rx = @bitCast(@as(u32, @truncate(pair)));
        wake_tx = @bitCast(@as(u32, @truncate(pair >> 32)));
        const rrc = future_u8.@"read-async"(wake_rx, &wake_byte);
        if (rrc != BLOCKED) {
            if (clock_subtask >= 0) {
                _ = subtaskCancel(clock_subtask);
                subtask.drop(clock_subtask);
            }
            future_u8.@"drop-readable"(wake_rx);
            if ((rrc & 0xf) != 0) {
                const dummy: u8 = 0;
                _ = future_u8.@"write-async"(wake_tx, &dummy);
            }
            future_u8.@"drop-writable"(wake_tx);
            const crc: u32 = @bitCast(subtaskCancel(sub_h));
            subtask.drop(sub_h);
            return (crc & 0xf) == 2;
        }
        slot.?.* = wake_tx;
    }

    const active_task = getActiveTask();
    const ws = waitable_set.new();
    waitable.join(sub_h, ws);
    if (clock_subtask >= 0) waitable.join(clock_subtask, ws);
    if (wake_rx >= 0) waitable.join(wake_rx, ws);

    var payload: [2]i32 = .{ 0, 0 };
    var completed = false;
    var woke_by_signal = false;
    var clock_done = false;
    while (true) {
        var ev: i32 = 0;
        if (active_task) |task| {
            const prev_ws = task.waitable_set;
            const prev_sub = task.subtask;
            task.subtask = sub_h;
            task.waitable_set = ws;
            task.suspendTask();
            defer {
                task.resumeTask();
                task.subtask = prev_sub;
                task.waitable_set = prev_ws;
            }
            ev = waitableSetWait(ws, &payload);
        } else {
            ev = waitableSetWait(ws, &payload);
        }
        if (ev == 0) continue;
        if (ev == @backingInt(EventCode.subtask) and (@as(u32, @bitCast(payload[1])) & 0xf) == 2) {
            if (payload[0] == sub_h) {
                completed = true;
                break;
            }
            if (clock_subtask >= 0 and payload[0] == clock_subtask) {
                clock_done = true;
                break;
            }
        }
        if (wake_rx >= 0 and ev == @backingInt(EventCode.future_read) and payload[0] == wake_rx) {
            woke_by_signal = true;
            break;
        }
    }

    waitable.join(sub_h, 0);
    if (clock_subtask >= 0) waitable.join(clock_subtask, 0);
    if (wake_rx >= 0) waitable.join(wake_rx, 0);

    if (clock_subtask >= 0) {
        if (!clock_done) _ = subtaskCancel(clock_subtask);
        subtask.drop(clock_subtask);
    }
    if (wake_rx >= 0) {
        if (slot.?.* == wake_tx) slot.?.* = -1;
        var signal_consumed = woke_by_signal;
        if (!woke_by_signal) {
            const crc = futureU8CancelRead(wake_rx);
            if ((crc & 0xf) == 0) signal_consumed = true;
        }
        future_u8.@"drop-readable"(wake_rx);
        if (!signal_consumed) {
            const dummy: u8 = 0;
            _ = future_u8.@"write-async"(wake_tx, &dummy);
        }
        future_u8.@"drop-writable"(wake_tx);
    }
    if (!completed) {
        const crc: u32 = @bitCast(subtaskCancel(sub_h));
        if ((crc & 0xf) == 2) completed = true;
    }
    subtask.drop(sub_h);
    waitable_set.drop(ws);
    return completed;
}

fn finishPendingTcpConnect(sock: *SocketState, block: bool) wasi.errno_t {
    if (sock.connect_subtask < 0) {
        return switch (sock.state) {
            .connected => .SUCCESS,
            .closed => if (sock.pending_error != 0) @fromBackingInt(sock.pending_error) else .CONNABORTED,
            else => .SUCCESS,
        };
    }
    endAsyncPoll(&sock.conn_poll);
    if (sock.conn_waiting) {
        if (!block) return .INPROGRESS;
        // Another cooperative thread owns the connect subtask; wait for it to finish.
        if (!lockWordInterruptible(&sock.conn_lock)) return .INTR;
        unlockWord(&sock.conn_lock);
        if (sock.connect_subtask < 0) {
            return switch (sock.state) {
                .connected => .SUCCESS,
                .closed => if (sock.pending_error != 0) @fromBackingInt(sock.pending_error) else .CONNABORTED,
                else => .INVAL,
            };
        }
    }

    if (block) {
        if (!lockWordInterruptible(&sock.conn_lock)) return .INTR;
    } else if (!tryLockWord(&sock.conn_lock)) return .INPROGRESS;
    defer unlockWord(&sock.conn_lock);
    if (sock.connect_subtask < 0) {
        return switch (sock.state) {
            .connected => .SUCCESS,
            .closed => if (sock.pending_error != 0) @fromBackingInt(sock.pending_error) else .CONNABORTED,
            else => .SUCCESS,
        };
    }

    const sub_h = sock.connect_subtask;
    sock.conn_waiting = true;
    defer sock.conn_waiting = false;

    if (block) {
        const completed = awaitSubtaskTimed(@intCast((@as(u32, @intCast(sub_h)) << 4) | 1), false, sock.sndtimeo_ns, null);
        if (!completed) {
            // Timed out or interrupted: connect_subtask was already cancelled and dropped by awaitSubtaskTimed.
            sock.connect_subtask = -1;
            sock.state = .closed;
            sock.pending_error = @backingInt(wasi.errno_t.TIMEDOUT);
            endInactivePolls(sock);
            return Interrupt.errnoOr(.TIMEDOUT);
        }
    } else {
        const polled = pollWaitableOnce(sub_h);
        if (!polled.ready) return .INPROGRESS;
        subtask.drop(sub_h);
    }
    sock.connect_subtask = -1;
    const err = socketResult20ToErrnoCtx(&sock.connect_ret, .connect, .connecting);
    if (err == .SUCCESS) {
        sock.state = .connected;
        sock.pending_error = 0;
    } else {
        sock.state = .closed;
        sock.pending_error = @backingInt(err);
    }
    endInactivePolls(sock);
    return err;
}

/// Ends waits that began while another thread owned the pending connection, so they have no operation.
fn endInactivePolls(sock: *SocketState) void {
    endAsyncPoll(&sock.rd_poll);
    endAsyncPoll(&sock.wr_poll);
}

fn finishTcpRecvStream(sock: *SocketState) void {
    if (sock.recv_stream >= 0) {
        stream_u8.@"drop-readable"(sock.recv_stream);
        sock.recv_stream = -1;
    }
    if (sock.recv_fut >= 0) {
        const fut = sock.recv_fut;
        sock.recv_fut = -1;
        const err = awaitSocketFuture(future_tcp_recv, fut);
        if (err != .SUCCESS) {
            sock.rd_err = @backingInt(err);
        }
    }
    sock.rd_eof = true;
}

fn finishTcpSendStreamOnDrop(sock: *SocketState) wasi.errno_t {
    if (sock.send_stream >= 0) {
        stream_u8.@"drop-writable"(sock.send_stream);
        sock.send_stream = -1;
    }
    sock.wr_closed = true;
    var err: wasi.errno_t = .PIPE;
    if (sock.send_fut >= 0) {
        const fut = sock.send_fut;
        sock.send_fut = -1;
        const ferr = awaitSocketFuture(future_tcp_send, fut);
        if (ferr != .SUCCESS) err = ferr;
    }
    sock.wr_err = @backingInt(err);
    return err;
}

fn ensureTcpRecvStream(sock: *SocketState) void {
    if (sock.recv_stream >= 0 or sock.rd_closed or sock.rd_eof) return;
    var pair: [2]i32 = .{ -1, -1 };
    sockets_types.@"[method]tcp-socket.receive"(sock.handle, &pair);
    sock.recv_stream = pair[0];
    sock.recv_fut = pair[1];
}

fn ensureTcpSendStream(sock: *SocketState) void {
    if (sock.send_stream >= 0 or sock.wr_closed) return;
    const pair = stream_u8.new();
    const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
    const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));
    sock.send_fut = sockets_types.@"[method]tcp-socket.send"(sock.handle, rx);
    sock.send_stream = tx;
}

fn decodeUdpRecvRet(sock: *SocketState) wasi.errno_t {
    if (sock.udp_recv_ret[0] != 0) {
        freeSocketErrorPayload(sock.udp_recv_ret[4..20]);
        const err = socketErrorCodeToErrnoCtx(sock.udp_recv_ret[4], .io, sock.state);
        sock.pending_udp_err = @backingInt(err);
        return err;
    }
    sock.pending_udp_ptr = std.mem.readInt(u32, sock.udp_recv_ret[4..8], .little);
    sock.pending_udp_len = std.mem.readInt(u32, sock.udp_recv_ret[8..12], .little);
    sock.pending_udp_addr = decodeIpSocketAddress(sock.udp_recv_ret[12..44]);
    sock.has_pending_udp = true;
    return .SUCCESS;
}

fn copyIntoIovs(src: []const u8, iovs: [*]const wasi.iovec_t, iovs_len: usize) usize {
    var copied: usize = 0;
    for (0..iovs_len) |i| {
        if (copied >= src.len) break;
        const iov = iovs[i];
        if (iov.len == 0) continue;
        const n = @min(iov.len, src.len - copied);
        @memcpy(iov.base[0..n], src[copied..][0..n]);
        copied += n;
    }
    return copied;
}

fn totalIovsLenChecked(comptime VecT: type, iovs: [*]const VecT, iovs_len: usize) ?usize {
    var total: usize = 0;
    for (0..iovs_len) |i| {
        total = std.math.add(usize, total, iovs[i].len) catch return null;
    }
    return total;
}

fn topUpTcpRxBufNonBlocking(sock: *SocketState) void {
    if (sock.rd_eof or sock.rd_closed) return;
    if (sock.peek_len > 0 and sock.peek_head > 0) {
        std.mem.copyForwards(u8, sock.rx_buf[0..sock.peek_len], sock.rx_buf[sock.peek_head..][0..sock.peek_len]);
        sock.peek_head = 0;
    }
    if (sock.peek_len >= sock.rx_buf.len) return;
    ensureTcpRecvStream(sock);
    if (sock.recv_stream < 0) return;

    const space = sock.rx_buf.len - sock.peek_len;
    var rc = stream_u8.@"read-async"(sock.recv_stream, sock.rx_buf[sock.peek_len..].ptr, space);
    if (@as(u32, @truncate(rc)) == BLOCKED) {
        const polled = pollWaitableOnce(sock.recv_stream);
        if (polled.ready) {
            rc = polled.payload;
        } else {
            const crc = streamU8CancelRead(sock.recv_stream);
            if ((crc & 0xf) == 2 and (crc >> 4) == 0) return;
            rc = crc;
        }
    }
    const status = rc & 0xf;
    const count: usize = @intCast(rc >> 4);
    sock.peek_len += count;
    if (status == 1) finishTcpRecvStream(sock);
}

fn sockReadV(
    sock: *SocketState,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    nread: *usize,
) callconv(.c) wasi.errno_t {
    const total_cap = totalIovsLenChecked(wasi.iovec_t, iovs, iovs_len) orelse return .INVAL;
    if (total_cap == 0) {
        nread.* = 0;
        return .SUCCESS;
    }
    var out_flags: SockMsgFlags = .{};
    return sockRecvState(sock, iovs, iovs_len, .{}, nread, &out_flags, null);
}

fn sockWriteV(
    sock: *SocketState,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    nwritten: *usize,
) callconv(.c) wasi.errno_t {
    return sockSendState(sock, iovs, iovs_len, .{}, null, nwritten);
}

fn sockAcceptP1(sock: *SocketState, flags: wasi.fdflags_t, out_fd: *wasi.fd_t) callconv(.c) wasi.errno_t {
    return sockAcceptState(sock, flags, out_fd, null);
}

fn sockRecvP1(
    sock: *SocketState,
    ri_data: [*]wasi.iovec_t,
    ri_data_len: usize,
    ri_flags: wasi.riflags_t,
    ro_datalen: *usize,
    ro_flags: *wasi.roflags_t,
) callconv(.c) wasi.errno_t {
    const flags: SockMsgFlags = .{
        .peek = (ri_flags & wasi.SOCK.RECV_PEEK) != 0,
        .waitall = (ri_flags & wasi.SOCK.RECV_WAITALL) != 0,
    };
    var out_flags: SockMsgFlags = .{};
    const err = sockRecvState(sock, ri_data, ri_data_len, flags, ro_datalen, &out_flags, null);
    ro_flags.* = if (out_flags.trunc) wasi.SOCK.RECV_DATA_TRUNCATED else 0;
    return err;
}

fn sockSendP1(
    sock: *SocketState,
    si_data: [*]const wasi.ciovec_t,
    si_data_len: usize,
    si_flags: wasi.siflags_t,
    so_datalen: *usize,
) callconv(.c) wasi.errno_t {
    _ = si_flags;
    return sockSendState(sock, si_data, si_data_len, .{}, null, so_datalen);
}

fn sockAcceptState(
    sock: *SocketState,
    flags: wasi.fdflags_t,
    out_fd: *wasi.fd_t,
    out_addr: ?*IpSocketAddress,
) wasi.errno_t {
    if (sock.kind != .tcp_socket) return .OPNOTSUPP;
    if (sock.nonblocking) {
        if (!tryLockWord(&sock.rd_lock)) return .AGAIN;
    } else {
        if (!lockWordInterruptible(&sock.rd_lock)) return .INTR;
    }
    defer unlockWord(&sock.rd_lock);
    endAsyncPoll(&sock.rd_poll);

    if (sock.state != .listening or sock.listen_stream < 0) return .INVAL;

    var accepted_handle: i32 = -1;
    if (sock.pending_accept_handle >= 0) {
        accepted_handle = sock.pending_accept_handle;
        sock.pending_accept_handle = -1;
    } else {
        if (sock.listen_eof) return .CONNABORTED;
        var rc = stream_tcp_socket.@"read-async"(sock.listen_stream, @ptrCast(&sock.pending_accept_slot), 1);
        if (@as(u32, @truncate(rc)) == BLOCKED) {
            if (sock.nonblocking) {
                const polled = pollWaitableOnce(sock.listen_stream);
                if (polled.ready) {
                    rc = polled.payload;
                } else {
                    const crc = streamTcpCancelRead(sock.listen_stream);
                    if ((crc & 0xf) == 2 and (crc >> 4) == 0) return .AGAIN;
                    rc = crc;
                }
            } else {
                const waited = waitWaitableTimed(sock.listen_stream, sock.rcvtimeo_ns, &sock.rd_wake_tx);
                if (waited.ready) {
                    rc = waited.payload;
                } else {
                    const crc = streamTcpCancelRead(sock.listen_stream);
                    if ((crc & 0xf) == 2 and (crc >> 4) == 0) return Interrupt.errnoOr(.AGAIN);
                    rc = crc;
                }
            }
        }
        const status = rc & 0xf;
        const count: usize = @intCast(rc >> 4);
        if (count == 0) {
            if (status == 1) {
                sock.listen_eof = true;
                return .CONNABORTED;
            }
            return .AGAIN;
        }
        accepted_handle = sock.pending_accept_slot;
        sock.pending_accept_slot = -1;
        if (status == 1) sock.listen_eof = true;
    }

    const slot_idx = allocUserFdSlot() orelse {
        sockets_types.@"[resource-drop]tcp-socket"(accepted_handle);
        return .MFILE;
    };
    const new_sock = std.heap.wasm_allocator.create(SocketState) catch {
        releaseUserFdSlot(slot_idx);
        sockets_types.@"[resource-drop]tcp-socket"(accepted_handle);
        return .NOMEM;
    };
    new_sock.* = .{
        .ref_count = 1,
        .kind = .tcp_socket,
        .family = sock.family,
        .state = .connected,
        .nonblocking = flags.NONBLOCK,
        .handle = accepted_handle,
    };

    if (out_addr) |dst| {
        var addr_ret: [36]u8 align(4) = @splat(0);
        sockets_types.@"[method]tcp-socket.get-remote-address"(accepted_handle, &addr_ret);
        if (addr_ret[0] == 0) {
            dst.* = decodeIpSocketAddress(addr_ret[4..36]);
        } else {
            freeSocketErrorPayload(addr_ret[4..20]);
            dst.* = .{ .family = sock.family };
        }
    }

    const entry = fdSlot(slot_idx).?;
    lockFdEntry(entry);
    entry.in_use = true;
    entry.reserved = false;
    entry.is_preopen = false;
    entry.append = false;
    entry.nonblocking = false;
    entry.kind = .tcp_socket;
    entry.handle = accepted_handle;
    entry.sock = new_sock;
    unlockFdEntry(entry);
    out_fd.* = @intCast(slot_idx);
    return .SUCCESS;
}

fn sockRecvState(
    sock: *SocketState,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_read: *usize,
    out_flags: *SockMsgFlags,
    out_src_addr: ?*IpSocketAddress,
) wasi.errno_t {
    out_read.* = 0;
    out_flags.* = .{};
    const is_nb = sock.nonblocking or flags.dontwait;
    const total_req = totalIovsLenChecked(wasi.iovec_t, iovs, iovs_len) orelse return .INVAL;

    if (sock.kind == .udp_socket) {
        if (is_nb) {
            if (!tryLockWord(&sock.rd_lock)) return .AGAIN;
        } else {
            if (!lockWordInterruptible(&sock.rd_lock)) return .INTR;
        }
        defer unlockWord(&sock.rd_lock);
        endAsyncPoll(&sock.rd_poll);

        if (sock.rd_closed) return .SUCCESS;

        if (!sock.has_pending_udp) {
            if (sock.pending_udp_err != 0) {
                const err: wasi.errno_t = @fromBackingInt(sock.pending_udp_err);
                sock.pending_udp_err = 0;
                return err;
            }
            if (!sock.udp_bound) return .INVAL;
            sock.udp_recv_ret = @splat(0);
            const cs = sockets_types.@"[method]udp-socket.receive"(sock.handle, &sock.udp_recv_ret);
            if (!awaitSubtaskTimed(cs, is_nb, sock.rcvtimeo_ns, &sock.rd_wake_tx)) {
                return if (sock.rd_closed) .SUCCESS else Interrupt.errnoOr(.AGAIN);
            }
            const dec_err = decodeUdpRecvRet(sock);
            if (sock.rd_closed) {
                if (sock.has_pending_udp) {
                    if (sock.pending_udp_len > 0) freeGuestSlice(@ptrFromInt(sock.pending_udp_ptr), sock.pending_udp_len);
                    sock.has_pending_udp = false;
                    sock.pending_udp_ptr = 0;
                    sock.pending_udp_len = 0;
                }
                return .SUCCESS;
            }
            if (dec_err != .SUCCESS) {
                sock.pending_udp_err = 0;
                return dec_err;
            }
        }

        const data_ptr: [*]u8 = if (sock.pending_udp_len > 0) @ptrFromInt(sock.pending_udp_ptr) else undefined;
        const data_slice: []const u8 = if (sock.pending_udp_len > 0) data_ptr[0..sock.pending_udp_len] else &.{};
        const copied = copyIntoIovs(data_slice, iovs, iovs_len);
        if (sock.pending_udp_len > total_req) {
            out_flags.trunc = true;
        }
        if (out_src_addr) |dst| dst.* = sock.pending_udp_addr;
        out_read.* = if (flags.trunc) sock.pending_udp_len else copied;

        if (!flags.peek) {
            if (sock.pending_udp_len > 0) {
                freeGuestSlice(data_ptr, sock.pending_udp_len);
            }
            sock.has_pending_udp = false;
            sock.pending_udp_ptr = 0;
            sock.pending_udp_len = 0;
        }
        return .SUCCESS;
    }

    // TCP socket
    if (sock.state == .connecting) {
        const cerr = finishPendingTcpConnect(sock, !is_nb);
        if (cerr == .INPROGRESS) return .AGAIN;
        if (cerr != .SUCCESS) return cerr;
    }

    if (is_nb) {
        if (!tryLockWord(&sock.rd_lock)) return .AGAIN;
    } else {
        if (!lockWordInterruptible(&sock.rd_lock)) return .INTR;
    }
    defer unlockWord(&sock.rd_lock);
    endAsyncPoll(&sock.rd_poll);

    if (sock.rd_closed) {
        if (sock.recv_stream >= 0) {
            stream_u8.@"drop-readable"(sock.recv_stream);
            sock.recv_stream = -1;
        }
        if (sock.recv_fut >= 0) {
            future_tcp_recv.@"drop-readable"(sock.recv_fut);
            sock.recv_fut = -1;
        }
        sock.peek_head = 0;
        sock.peek_len = 0;
        return .SUCCESS;
    }

    if (sock.state != .connected) {
        if (sock.rd_eof) return .SUCCESS;
        return .NOTCONN;
    }

    if (total_req == 0) return .SUCCESS;

    if (out_src_addr) |dst| {
        var addr_ret: [36]u8 align(4) = @splat(0);
        sockets_types.@"[method]tcp-socket.get-remote-address"(sock.handle, &addr_ret);
        if (addr_ret[0] == 0) {
            dst.* = decodeIpSocketAddress(addr_ret[4..36]);
        } else {
            freeSocketErrorPayload(addr_ret[4..20]);
        }
    }

    var total: usize = 0;
    var iov_idx: usize = 0;
    var iov_off: usize = 0;

    // 1. Handle MSG_PEEK with buffer compaction & top-up so newly arrived bytes are visible.
    if (flags.peek) {
        if (sock.peek_len > 0 and sock.peek_len < total_req and sock.peek_len < sock.rx_buf.len and !sock.rd_eof) {
            topUpTcpRxBufNonBlocking(sock);
        }
        if (sock.peek_len > 0 and (!flags.waitall or sock.peek_len >= @min(total_req, sock.rx_buf.len) or sock.rd_eof)) {
            out_read.* = copyIntoIovs(sock.rx_buf[sock.peek_head..][0..sock.peek_len], iovs, iovs_len);
            return .SUCCESS;
        }
        if (sock.rd_eof) {
            if (sock.peek_len > 0) {
                out_read.* = copyIntoIovs(sock.rx_buf[sock.peek_head..][0..sock.peek_len], iovs, iovs_len);
                return .SUCCESS;
            }
            if (sock.rd_err != 0) {
                const err: wasi.errno_t = @fromBackingInt(sock.rd_err);
                sock.rd_err = 0;
                return err;
            }
            return .SUCCESS;
        }
        ensureTcpRecvStream(sock);
        if (sock.recv_stream < 0) {
            out_read.* = copyIntoIovs(sock.rx_buf[sock.peek_head..][0..sock.peek_len], iovs, iovs_len);
            return .SUCCESS;
        }
        if (sock.peek_len > 0 and sock.peek_head > 0) {
            std.mem.copyForwards(u8, sock.rx_buf[0..sock.peek_len], sock.rx_buf[sock.peek_head..][0..sock.peek_len]);
            sock.peek_head = 0;
        }
        const target = @min(total_req, sock.rx_buf.len);
        while (sock.peek_len < target and !sock.rd_eof and !sock.rd_closed) {
            const space = sock.rx_buf.len - sock.peek_len;
            var rc = stream_u8.@"read-async"(sock.recv_stream, sock.rx_buf[sock.peek_len..].ptr, space);
            if (@as(u32, @truncate(rc)) == BLOCKED) {
                if (is_nb) {
                    const polled = pollWaitableOnce(sock.recv_stream);
                    if (polled.ready) {
                        rc = polled.payload;
                    } else {
                        const crc = streamU8CancelRead(sock.recv_stream);
                        if ((crc & 0xf) == 2 and (crc >> 4) == 0) {
                            if (sock.peek_len > 0) break;
                            return .AGAIN;
                        }
                        rc = crc;
                    }
                } else {
                    const waited = waitWaitableTimed(sock.recv_stream, sock.rcvtimeo_ns, &sock.rd_wake_tx);
                    if (waited.ready) {
                        rc = waited.payload;
                    } else {
                        const crc = streamU8CancelRead(sock.recv_stream);
                        if ((crc & 0xf) == 2 and (crc >> 4) == 0) {
                            if (sock.rd_closed) {
                                if (sock.recv_stream >= 0) {
                                    stream_u8.@"drop-readable"(sock.recv_stream);
                                    sock.recv_stream = -1;
                                }
                                if (sock.recv_fut >= 0) {
                                    future_tcp_recv.@"drop-readable"(sock.recv_fut);
                                    sock.recv_fut = -1;
                                }
                                return .SUCCESS;
                            }
                            if (sock.peek_len > 0) break;
                            return Interrupt.errnoOr(.AGAIN);
                        }
                        rc = crc;
                    }
                }
            }
            const status = rc & 0xf;
            const count: usize = @intCast(rc >> 4);
            sock.peek_len += count;
            if (status == 1) {
                finishTcpRecvStream(sock);
                break;
            }
            if (status == 2) {
                if (sock.rd_closed) return .SUCCESS;
                if (sock.peek_len > 0) break;
                return .AGAIN;
            }
            if (!flags.waitall and sock.peek_len > 0) break;
            if (count == 0) break;
        }
        if (sock.peek_len > 0) {
            out_read.* = copyIntoIovs(sock.rx_buf[0..sock.peek_len], iovs, iovs_len);
            return .SUCCESS;
        }
        if (sock.rd_err != 0) {
            const err: wasi.errno_t = @fromBackingInt(sock.rd_err);
            sock.rd_err = 0;
            return err;
        }
        return .SUCCESS;
    }

    // 2. Drain buffered peek/poll bytes first.
    if (sock.peek_len > 0) {
        const avail = sock.rx_buf[sock.peek_head..][0..sock.peek_len];
        const copied = copyIntoIovs(avail, iovs, iovs_len);
        total += copied;
        sock.peek_head += copied;
        sock.peek_len -= copied;
        if (sock.peek_len == 0) sock.peek_head = 0;
        if (!flags.waitall or total >= total_req) {
            out_read.* = total;
            return .SUCCESS;
        }
        var rem = total;
        while (iov_idx < iovs_len and rem > 0) {
            const ilen = iovs[iov_idx].len;
            if (rem >= ilen) {
                rem -= ilen;
                iov_idx += 1;
            } else {
                iov_off = rem;
                rem = 0;
            }
        }
    }

    // 3. Check EOF/error if stream already ended.
    if (sock.rd_eof) {
        if (total > 0) {
            out_read.* = total;
            return .SUCCESS;
        }
        if (sock.rd_err != 0) {
            const err: wasi.errno_t = @fromBackingInt(sock.rd_err);
            sock.rd_err = 0;
            return err;
        }
        return .SUCCESS;
    }

    ensureTcpRecvStream(sock);
    if (sock.recv_stream < 0) {
        out_read.* = total;
        return .SUCCESS;
    }

    // 4. Direct read into user iovecs (clamped to max_canon_stream_len per call).
    while (iov_idx < iovs_len) {
        if (sock.rd_closed) {
            if (sock.recv_stream >= 0) {
                stream_u8.@"drop-readable"(sock.recv_stream);
                sock.recv_stream = -1;
            }
            if (sock.recv_fut >= 0) {
                future_tcp_recv.@"drop-readable"(sock.recv_fut);
                sock.recv_fut = -1;
            }
            break;
        }
        const iov = iovs[iov_idx];
        if (iov_off >= iov.len) {
            iov_idx += 1;
            iov_off = 0;
            continue;
        }
        const chunk_len = @min(iov.len - iov_off, max_canon_stream_len);
        var rc = stream_u8.@"read-async"(sock.recv_stream, iov.base + iov_off, chunk_len);
        if (@as(u32, @truncate(rc)) == BLOCKED) {
            if (is_nb) {
                const polled = pollWaitableOnce(sock.recv_stream);
                if (polled.ready) {
                    rc = polled.payload;
                } else {
                    const crc = streamU8CancelRead(sock.recv_stream);
                    if ((crc & 0xf) == 2 and (crc >> 4) == 0) {
                        if (total > 0) {
                            out_read.* = total;
                            return .SUCCESS;
                        }
                        return .AGAIN;
                    }
                    rc = crc;
                }
            } else {
                const waited = waitWaitableTimed(sock.recv_stream, sock.rcvtimeo_ns, &sock.rd_wake_tx);
                if (waited.ready) {
                    rc = waited.payload;
                } else {
                    const crc = streamU8CancelRead(sock.recv_stream);
                    if ((crc & 0xf) == 2 and (crc >> 4) == 0) {
                        if (sock.rd_closed) {
                            if (sock.recv_stream >= 0) {
                                stream_u8.@"drop-readable"(sock.recv_stream);
                                sock.recv_stream = -1;
                            }
                            if (sock.recv_fut >= 0) {
                                future_tcp_recv.@"drop-readable"(sock.recv_fut);
                                sock.recv_fut = -1;
                            }
                            out_read.* = total;
                            return .SUCCESS;
                        }
                        if (total > 0) {
                            out_read.* = total;
                            return .SUCCESS;
                        }
                        return Interrupt.errnoOr(.AGAIN);
                    }
                    rc = crc;
                }
            }
        }
        const status = rc & 0xf;
        const count: usize = @intCast(rc >> 4);
        iov_off += count;
        total += count;

        if (status == 1) {
            finishTcpRecvStream(sock);
            if (total > 0) {
                out_read.* = total;
                return .SUCCESS;
            }
            if (sock.rd_err != 0) {
                const err: wasi.errno_t = @fromBackingInt(sock.rd_err);
                sock.rd_err = 0;
                return err;
            }
            return .SUCCESS;
        }
        if (status == 2) {
            if (sock.rd_closed) {
                if (sock.recv_stream >= 0) {
                    stream_u8.@"drop-readable"(sock.recv_stream);
                    sock.recv_stream = -1;
                }
                if (sock.recv_fut >= 0) {
                    future_tcp_recv.@"drop-readable"(sock.recv_fut);
                    sock.recv_fut = -1;
                }
                out_read.* = total;
                return .SUCCESS;
            }
            if (total > 0) {
                out_read.* = total;
                return .SUCCESS;
            }
            return .AGAIN;
        }
        // Standard TCP recv returns as soon as any bytes arrive unless MSG_WAITALL is set.
        if (!flags.waitall and total > 0) {
            out_read.* = total;
            return .SUCCESS;
        }
        if (count == 0) break;
    }

    out_read.* = total;
    return .SUCCESS;
}

fn sockSendState(
    sock: *SocketState,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    dest_addr: ?IpSocketAddress,
    out_written: *usize,
) wasi.errno_t {
    out_written.* = 0;
    const is_nb = sock.nonblocking or flags.dontwait;

    if (sock.kind == .udp_socket) {
        const total_len = totalIovsLenChecked(wasi.ciovec_t, iovs, iovs_len) orelse return .MSGSIZE;
        if (is_nb) {
            if (!tryLockWord(&sock.wr_lock)) return .AGAIN;
        } else {
            if (!lockWordInterruptible(&sock.wr_lock)) return .INTR;
        }
        defer unlockWord(&sock.wr_lock);

        if (sock.wr_closed) return .PIPE;

        if (dest_addr) |d| {
            if (d.family != sock.family) return .AFNOSUPPORT;
        } else if (!sock.udp_connected) {
            return .DESTADDRREQ;
        }

        if (total_len > 65536) return .MSGSIZE;

        var data_ptr: usize = 0;
        var stack_buf: [4096]u8 = undefined;
        var heap_buf: ?[]u8 = null;
        defer if (heap_buf) |hb| std.heap.wasm_allocator.free(hb);

        var non_empty_count: usize = 0;
        var single_ptr: usize = 0;
        for (0..iovs_len) |i| {
            if (iovs[i].len > 0) {
                non_empty_count += 1;
                single_ptr = @intFromPtr(iovs[i].base);
            }
        }
        if (total_len == 0) {
            data_ptr = @intFromPtr(&stack_buf);
        } else if (non_empty_count == 1 and single_ptr <= std.math.maxInt(u32)) {
            data_ptr = single_ptr;
        } else if (total_len <= stack_buf.len and @intFromPtr(&stack_buf) <= std.math.maxInt(u32)) {
            var off: usize = 0;
            for (0..iovs_len) |i| {
                if (iovs[i].len == 0) continue;
                @memcpy(stack_buf[off..][0..iovs[i].len], iovs[i].base[0..iovs[i].len]);
                off += iovs[i].len;
            }
            data_ptr = @intFromPtr(&stack_buf);
        } else {
            const hb = std.heap.wasm_allocator.alloc(u8, total_len) catch return .NOMEM;
            heap_buf = hb;
            var off: usize = 0;
            for (0..iovs_len) |i| {
                if (iovs[i].len == 0) continue;
                @memcpy(hb[off..][0..iovs[i].len], iovs[i].base[0..iovs[i].len]);
                off += iovs[i].len;
            }
            data_ptr = @intFromPtr(hb.ptr);
        }
        if (data_ptr > std.math.maxInt(u32)) return .FAULT;

        var params: [48]u8 align(4) = packUdpSendParams(sock.handle, data_ptr, total_len, dest_addr);
        var ret: [20]u8 align(4) = @splat(0);
        const cs = sockets_types.@"[method]udp-socket.send"(&params, &ret);
        if (!awaitSubtaskTimed(cs, is_nb, sock.sndtimeo_ns, null)) {
            return Interrupt.errnoOr(.AGAIN);
        }
        if (ret[0] != 0) {
            const raw_code = ret[4];
            freeSocketErrorPayload(ret[4..20]);
            if (raw_code == 2 and sock.udp_connected and dest_addr != null) {
                return .ISCONN;
            }
            return socketErrorCodeToErrnoCtx(raw_code, .udp_send, sock.state);
        }
        if (!sock.udp_bound) {
            sock.udp_bound = true;
            endAsyncPoll(&sock.rd_poll);
        }
        out_written.* = total_len;
        return .SUCCESS;
    }

    // TCP socket
    const total_req = totalIovsLenChecked(wasi.ciovec_t, iovs, iovs_len) orelse return .INVAL;

    if (sock.state == .connecting) {
        const cerr = finishPendingTcpConnect(sock, !is_nb);
        if (cerr == .INPROGRESS) return .AGAIN;
        if (cerr != .SUCCESS) return cerr;
    }

    if (is_nb) {
        if (!tryLockWord(&sock.wr_lock)) return .AGAIN;
    } else {
        if (!lockWordInterruptible(&sock.wr_lock)) return .INTR;
    }
    defer unlockWord(&sock.wr_lock);
    endAsyncPoll(&sock.wr_poll);

    if (sock.wr_closed) {
        return if (sock.wr_err != 0) @fromBackingInt(sock.wr_err) else .PIPE;
    }
    if (sock.state != .connected) return .NOTCONN;

    if (total_req == 0) return .SUCCESS;

    ensureTcpSendStream(sock);
    if (sock.send_stream < 0) return .PIPE;

    // Coalesce small multi-iovec TCP writes into one contiguous chunk to avoid
    // splitting scatter-gather writes across separate stream transfers.
    var coal_buf: [4096]u8 = undefined;
    var single_iov: [1]wasi.ciovec_t = undefined;
    var send_iovs = iovs;
    var send_iovs_len = iovs_len;
    if (iovs_len > 1 and total_req <= coal_buf.len) {
        var off: usize = 0;
        for (0..iovs_len) |i| {
            if (iovs[i].len == 0) continue;
            @memcpy(coal_buf[off..][0..iovs[i].len], iovs[i].base[0..iovs[i].len]);
            off += iovs[i].len;
        }
        single_iov[0] = .{ .base = &coal_buf, .len = off };
        send_iovs = &single_iov;
        send_iovs_len = 1;
    }

    var total: usize = 0;
    for (0..send_iovs_len) |i| {
        const iov = send_iovs[i];
        var off: usize = 0;
        while (off < iov.len) {
            if (sock.wr_closed) {
                _ = initiateTcpShutdownWr(sock);
                if (total > 0) {
                    out_written.* = total;
                    return .SUCCESS;
                }
                return if (sock.wr_err != 0) @fromBackingInt(sock.wr_err) else .PIPE;
            }
            const chunk_len = @min(iov.len - off, max_canon_stream_len);
            var rc = stream_u8.@"write-async"(sock.send_stream, iov.base + off, chunk_len);
            if (@as(u32, @truncate(rc)) == BLOCKED) {
                if (is_nb) {
                    const polled = pollWaitableOnce(sock.send_stream);
                    if (polled.ready) {
                        rc = polled.payload;
                    } else {
                        const crc = streamU8CancelWrite(sock.send_stream);
                        if ((crc & 0xf) == 2 and (crc >> 4) == 0) {
                            sock.wr_backpressure = true;
                            if (total > 0) {
                                out_written.* = total;
                                return .SUCCESS;
                            }
                            return .AGAIN;
                        }
                        rc = crc;
                    }
                } else {
                    const waited = waitWaitableTimed(sock.send_stream, sock.sndtimeo_ns, &sock.wr_wake_tx);
                    if (waited.ready) {
                        rc = waited.payload;
                    } else {
                        const crc = streamU8CancelWrite(sock.send_stream);
                        if ((crc & 0xf) == 2 and (crc >> 4) == 0) {
                            if (sock.wr_closed) {
                                _ = initiateTcpShutdownWr(sock);
                                if (total > 0) {
                                    out_written.* = total;
                                    return .SUCCESS;
                                }
                                return if (sock.wr_err != 0) @fromBackingInt(sock.wr_err) else .PIPE;
                            }
                            sock.wr_backpressure = true;
                            if (total > 0) {
                                out_written.* = total;
                                return .SUCCESS;
                            }
                            return Interrupt.errnoOr(.AGAIN);
                        }
                        rc = crc;
                    }
                }
            }
            const status = rc & 0xf;
            const count: usize = @intCast(rc >> 4);
            off += count;
            total += count;
            if (count > 0) sock.wr_backpressure = false;
            if (status == 1) {
                const werr = finishTcpSendStreamOnDrop(sock);
                if (total > 0) {
                    out_written.* = total;
                    return .SUCCESS;
                }
                return werr;
            }
            if (status == 2) {
                if (sock.wr_closed) {
                    _ = initiateTcpShutdownWr(sock);
                    if (total > 0) {
                        out_written.* = total;
                        return .SUCCESS;
                    }
                    return if (sock.wr_err != 0) @fromBackingInt(sock.wr_err) else .PIPE;
                }
                sock.wr_backpressure = true;
                if (total > 0) {
                    out_written.* = total;
                    return .SUCCESS;
                }
                return .AGAIN;
            }
            if (is_nb and total > 0) {
                out_written.* = total;
                return .SUCCESS;
            }
            if (count == 0) break;
        }
    }

    out_written.* = total;
    return .SUCCESS;
}

/// Closes the TCP send stream to initiate FIN without blocking on the host
/// draining queued bytes (POSIX `shutdown(SHUT_WR)` semantics). Polls
/// `send_fut` non-blockingly so any immediate error is reported, while keeping
/// an in-flight `send_fut` alive until `sockDestroy` so the host completes
/// draining and emits FIN. Caller must hold `sock.wr_lock`.
fn initiateTcpShutdownWr(sock: *SocketState) wasi.errno_t {
    if (sock.send_stream < 0 and sock.send_fut < 0) {
        const pair = stream_u8.new();
        const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
        const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));
        sock.send_fut = sockets_types.@"[method]tcp-socket.send"(sock.handle, rx);
        stream_u8.@"drop-writable"(tx);
    } else if (sock.send_stream >= 0) {
        stream_u8.@"drop-writable"(sock.send_stream);
        sock.send_stream = -1;
    }
    if (sock.send_fut >= 0) {
        var fut_ret: [20]u8 align(4) = @splat(0);
        const frc = future_tcp_send.@"read-async"(sock.send_fut, &fut_ret);
        var completed = (frc != BLOCKED);
        if (!completed) {
            const crc = futureTcpSendCancelRead(sock.send_fut);
            if ((crc & 0xf) == 0) completed = true;
        }
        if (completed) {
            future_tcp_send.@"drop-readable"(sock.send_fut);
            sock.send_fut = -1;
            const ferr = socketResult20ToErrno(&fut_ret);
            if (ferr != .SUCCESS) {
                sock.wr_err = @backingInt(ferr);
                return ferr;
            }
        }
    }
    return .SUCCESS;
}

fn sockShutdownState(sock: *SocketState, how: wasi.sdflags_t) callconv(.c) wasi.errno_t {
    if (!how.RD and !how.WR) return .INVAL;
    if (sock.kind == .udp_socket) {
        if (!sock.udp_connected) return .NOTCONN;
        if (how.RD) {
            sock.rd_closed = true;
            if (tryLockWord(&sock.rd_lock)) {
                defer unlockWord(&sock.rd_lock);
                endAsyncPoll(&sock.rd_poll);
                if (sock.has_pending_udp) {
                    if (sock.pending_udp_len > 0) freeGuestSlice(@ptrFromInt(sock.pending_udp_ptr), sock.pending_udp_len);
                    sock.has_pending_udp = false;
                    sock.pending_udp_ptr = 0;
                    sock.pending_udp_len = 0;
                }
            } else {
                signalWakeFuture(&sock.rd_wake_tx);
            }
        }
        if (how.WR) sock.wr_closed = true;
        return .SUCCESS;
    }

    if (sock.state == .connecting) {
        const cerr = finishPendingTcpConnect(sock, !sock.nonblocking);
        if (cerr != .SUCCESS and cerr != .INPROGRESS) return cerr;
    }
    if (sock.state != .connected) return .NOTCONN;

    var res_err: wasi.errno_t = .SUCCESS;
    if (how.WR) {
        if (!sock.wr_closed) {
            endAsyncPoll(&sock.wr_poll);
            sock.wr_closed = true;
            if (tryLockWord(&sock.wr_lock)) {
                defer unlockWord(&sock.wr_lock);
                const ferr = initiateTcpShutdownWr(sock);
                if (ferr != .SUCCESS) res_err = ferr;
            } else {
                signalWakeFuture(&sock.wr_wake_tx);
            }
        }
    }
    if (how.RD) {
        sock.rd_closed = true;
        sock.rd_eof = true;
        if (tryLockWord(&sock.rd_lock)) {
            defer unlockWord(&sock.rd_lock);
            endAsyncPoll(&sock.rd_poll);
            ensureTcpRecvStream(sock);
            if (sock.recv_stream >= 0) {
                stream_u8.@"drop-readable"(sock.recv_stream);
                sock.recv_stream = -1;
            }
            if (sock.recv_fut >= 0) {
                future_tcp_recv.@"drop-readable"(sock.recv_fut);
                sock.recv_fut = -1;
            }
            sock.peek_head = 0;
            sock.peek_len = 0;
        } else {
            // Signal the blocked reader via its future_u8 wake channel so it detaches
            // recv_stream from its waitable_set, cancels safely, and returns EOF.
            signalWakeFuture(&sock.rd_wake_tx);
        }
    }
    return res_err;
}

const PollSlotKind = enum(u8) {
    clock,
    immediate,
    tcp_recv,
    tcp_accept,
    tcp_connect_read,
    tcp_connect_write,
    tcp_write_probe,
    udp_recv,
    stdin,
    /// An `AsyncPoll` already waits for the same thing, and wakes this one when it ends.
    other_poll,
    inactive,
};

/// A component model waitable for `pollWaitables`: a subtask, or an end of a stream or future with an
/// operation in progress.
pub const PollWaitable = extern struct {
    waitable: i32,
    /// The `EventCode` that was delivered, or 0.
    event: i32 = 0,
    /// The second word of the event, such as the subtask state or the stream copy result.
    payload: u32 = 0,
};

/// Stores the event if it belongs to one of `items`. A subtask that only started is not an event.
fn dispatchPollWaitable(items: []PollWaitable, ev: i32, payload: [2]i32) bool {
    const code: u32 = @bitCast(payload[1]);
    if (ev == @backingInt(EventCode.subtask) and (code & 0xf) < 2) return false;
    for (items) |*item| {
        if (item.waitable != payload[0] or item.event != 0) continue;
        item.event = ev;
        item.payload = code;
        return true;
    }
    return false;
}

/// Receives the events of `items` that are available without blocking, and returns their number.
fn pollReadyWaitables(items: []PollWaitable) usize {
    const ws = waitable_set.new();
    for (items) |item| waitable.join(item.waitable, ws);
    var ready: usize = 0;
    var payload: [2]i32 = .{ 0, 0 };
    while (true) {
        const ev = waitableSetPoll(ws, &payload);
        if (ev == 0) break;
        if (dispatchPollWaitable(items, ev, payload)) ready += 1;
    }
    for (items) |item| waitable.join(item.waitable, 0);
    waitable_set.drop(ws);
    return ready;
}

/// Makes the next call of `poll_oneoff` in this thread wait for `items` too, unless
/// `endPollWaitables` is called first. Returns whether the call should not block, because events are
/// already available.
pub fn pollWaitables(items: []PollWaitable) bool {
    for (items) |*item| {
        item.event = 0;
        item.payload = 0;
    }
    if (items.len == 0) return false;
    if (pollReadyWaitables(items) != 0) return true;
    const gs = globalState();
    if (gs.sock_ops == null) gs.sock_ops = &sock_ops_impl;
    gs.poll_waitables = items.ptr;
    gs.poll_waitables_len = items.len;
    return false;
}

pub fn endPollWaitables() void {
    globalState().poll_waitables = null;
}

const PollSlot = struct {
    kind: PollSlotKind = .immediate,
    sock: ?*SocketState = null,
    other_poll: ?*AsyncPoll = null,
    waitable: i32 = -1,
    owns_waitable: bool = false,
    ready: bool = false,
    ev_err: wasi.errno_t = .SUCCESS,
    ev_nbytes: u64 = 0,
    ev_flags: wasi.eventrwflags_t = 0,
    clock_rel_ns: u64 = 0,
    wake_rx: i32 = -1,
    wake_tx: i32 = -1,
    wake_byte: u8 = 0,
    wake_slot: ?*i32 = null,
    woke: bool = false,

    fn waitForOther(slot: *PollSlot, other: *AsyncPoll) void {
        slot.kind = .other_poll;
        slot.other_poll = other;
    }
};

fn attachPollWakeFuture(slot: *PollSlot, ws: i32, wake_slot: *i32) void {
    if (globalState().fd_lock_wait_fn == null) return;
    const pair = future_u8.new();
    const rx: i32 = @bitCast(@as(u32, @truncate(pair)));
    const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));
    const rrc = future_u8.@"read-async"(rx, &slot.wake_byte);
    if (rrc != BLOCKED) {
        future_u8.@"drop-readable"(rx);
        if ((rrc & 0xf) != 0) {
            const dummy: u8 = 0;
            _ = future_u8.@"write-async"(tx, &dummy);
        }
        future_u8.@"drop-writable"(tx);
        return;
    }
    slot.wake_rx = rx;
    slot.wake_tx = tx;
    slot.wake_slot = wake_slot;
    wake_slot.* = tx;
    waitable.join(rx, ws);
}

fn detachAndCleanupPollWakeFutures(slots: []PollSlot) void {
    for (slots) |*slot| {
        if (slot.wake_rx < 0) continue;
        waitable.join(slot.wake_rx, 0);
        if (slot.wake_slot) |ws_ptr| {
            if (ws_ptr.* == slot.wake_tx) ws_ptr.* = -1;
        }
        var consumed = slot.woke;
        if (!consumed) {
            const crc = futureU8CancelRead(slot.wake_rx);
            if ((crc & 0xf) == 0) consumed = true;
        }
        future_u8.@"drop-readable"(slot.wake_rx);
        if (!consumed) {
            const dummy: u8 = 0;
            _ = future_u8.@"write-async"(slot.wake_tx, &dummy);
        }
        future_u8.@"drop-writable"(slot.wake_tx);
        slot.wake_rx = -1;
        slot.wake_tx = -1;
        slot.wake_slot = null;
    }
}

/// The state that `poll_oneoff` and `AsyncPoll` have in common.
const StartedPoll = struct {
    subs: []const wasi.subscription_t,
    slots: []PollSlot,
    /// Unique sockets whose `rd_lock`, `wr_lock`, or `conn_lock` is held.
    locked: []*SocketState,
    wr_locked: []*SocketState,
    conn_owned: []*SocketState,
    has_stdin_lock: bool,
    has_clock: bool,
    /// Whether something is ready, or the poll must not wait.
    is_done: bool,
    num_pending_fd: usize,

    fn unlock(started: *const StartedPoll) void {
        for (started.conn_owned) |sk| {
            sk.conn_waiting = false;
            unlockWord(&sk.conn_lock);
            if (sk.state != .connecting) endInactivePolls(sk);
        }
        for (started.wr_locked) |sk| unlockWord(&sk.wr_lock);
        for (started.locked) |sk| unlockWord(&sk.rd_lock);
        if (started.has_stdin_lock) unlockWord(&globalState().stdin_peek.lock);
    }
};

fn releasePollSockets(slots: []const PollSlot) void {
    for (slots) |slot| {
        if (slot.sock) |sk| sockRelease(sk);
    }
}

fn sockPollOneoff(
    in: *const wasi.subscription_t,
    out: *wasi.event_t,
    nsubscriptions: usize,
    nevents: *usize,
) callconv(.c) wasi.errno_t {
    nevents.* = 0;
    // Take these before anything can switch to another thread that calls `poll_oneoff`.
    const gs = globalState();
    const extra: []PollWaitable = if (gs.poll_waitables) |ptr| ptr[0..gs.poll_waitables_len] else &.{};
    gs.poll_waitables = null;
    if (nsubscriptions == 0) return .SUCCESS;

    const subs: [*]const wasi.subscription_t = @ptrCast(in);
    const events: [*]wasi.event_t = @ptrCast(out);

    // Almost every `poll` is small, so it does not allocate memory.
    var stack_slots: [64]PollSlot = undefined;
    var heap_slots: ?[]PollSlot = null;
    defer if (heap_slots) |hs| std.heap.wasm_allocator.free(hs);

    const slots: []PollSlot = if (nsubscriptions <= stack_slots.len)
        stack_slots[0..nsubscriptions]
    else blk: {
        const hs = std.heap.wasm_allocator.alloc(PollSlot, nsubscriptions) catch return .NOMEM;
        heap_slots = hs;
        break :blk hs;
    };

    var stack_locked: [64]*SocketState = undefined;
    var heap_locked: ?[]*SocketState = null;
    defer if (heap_locked) |hl| std.heap.wasm_allocator.free(hl);
    const locked_buf: []*SocketState = if (nsubscriptions <= stack_locked.len)
        stack_locked[0..nsubscriptions]
    else blk: {
        const hl = std.heap.wasm_allocator.alloc(*SocketState, nsubscriptions) catch return .NOMEM;
        heap_locked = hl;
        break :blk hl;
    };

    var stack_wr_locked: [64]*SocketState = undefined;
    var heap_wr_locked: ?[]*SocketState = null;
    defer if (heap_wr_locked) |hw| std.heap.wasm_allocator.free(hw);
    const wr_locked_buf: []*SocketState = if (nsubscriptions <= stack_wr_locked.len)
        stack_wr_locked[0..nsubscriptions]
    else blk: {
        const hw = std.heap.wasm_allocator.alloc(*SocketState, nsubscriptions) catch return .NOMEM;
        heap_wr_locked = hw;
        break :blk hw;
    };

    var stack_conn_owned: [64]*SocketState = undefined;
    var heap_conn_owned: ?[]*SocketState = null;
    defer if (heap_conn_owned) |hc| std.heap.wasm_allocator.free(hc);
    const conn_owned_buf: []*SocketState = if (nsubscriptions <= stack_conn_owned.len)
        stack_conn_owned[0..nsubscriptions]
    else blk: {
        const hc = std.heap.wasm_allocator.alloc(*SocketState, nsubscriptions) catch return .NOMEM;
        heap_conn_owned = hc;
        break :blk hc;
    };

    const started = startPoll(subs[0..nsubscriptions], slots, locked_buf, wr_locked_buf, conn_owned_buf, .blocking, false);
    defer {
        started.unlock();
        releasePollSockets(slots);
    }
    if (!started.is_done) return waitStartedPoll(&started, extra, events, nevents);
    nevents.* = emitReadyPollEvents(subs, slots, events);
    return .SUCCESS;
}

const PollMode = enum {
    /// Ends every `AsyncPoll` for the same descriptors.
    blocking,
    /// If an `AsyncPoll` already waits for a descriptor, the slot refers to it.
    async,
};

/// Locks the descriptors, and starts an operation for each one that is not ready. If something is ready, the
/// other operations are cancelled. This is inline so that `poll` does not pay for `AsyncPoll`.
inline fn startPoll(
    all_subs: []const wasi.subscription_t,
    slots: []PollSlot,
    locked_buf: []*SocketState,
    wr_locked_buf: []*SocketState,
    conn_owned_buf: []*SocketState,
    comptime mode: PollMode,
    /// Whether the poll must not wait, as with a clock of 0 ns.
    poll_now: bool,
) StartedPoll {
    const subs = all_subs.ptr;
    const nsubscriptions = all_subs.len;
    var num_locked: usize = 0;
    var num_wr_locked: usize = 0;
    var num_conn_owned: usize = 0;
    for (0..nsubscriptions) |i| slots[i] = .{};

    // Acquire socket refs and collect unique sockets requiring rd_lock / wr_lock.
    var has_clock = poll_now;
    var has_zero_clock = poll_now;
    var has_stdin = false;
    var has_ready_file = false;
    for (0..nsubscriptions) |i| {
        const sub = subs[i];
        if (sub.u.tag == .CLOCK) {
            has_clock = true;
            const cs = sub.u.u.clock;
            if (clockRelativeTimeoutNs(cs.id, cs.timeout, (cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0) == 0) {
                has_zero_clock = true;
            }
        } else if (sub.u.tag == .FD_READ or sub.u.tag == .FD_WRITE) {
            const fd = if (sub.u.tag == .FD_READ) sub.u.u.fd_read.fd else sub.u.u.fd_write.fd;
            const acq = acquireSocket(fd);
            if (acq.sock) |sk| {
                slots[i].sock = sk;
                if (sub.u.tag == .FD_READ) {
                    var dup = false;
                    for (0..num_locked) |k| {
                        if (locked_buf[k] == sk) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        locked_buf[num_locked] = sk;
                        num_locked += 1;
                    }
                } else if (sk.kind == .tcp_socket) {
                    var dup = false;
                    for (0..num_wr_locked) |k| {
                        if (wr_locked_buf[k] == sk) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        wr_locked_buf[num_wr_locked] = sk;
                        num_wr_locked += 1;
                    }
                }
            } else if (isStdinRead(sub) and isStdStream(0)) {
                has_stdin = true;
            } else if (evalNonSocketFdPoll(sub.userdata, sub.u.tag, fd) != null) {
                has_ready_file = true;
            }
        }
    }

    // If this may have to wait for standard input, do that before locking sockets. If not, lock it last.
    const peek = &globalState().stdin_peek;
    const has_limit = has_clock or has_ready_file;
    if (has_stdin and !has_limit) lockWord(&peek.lock);

    // Lock unique read-polled sockets, then write-polled TCP sockets, each in ascending
    // pointer order to avoid AB/BA deadlock. On 0ms polls, use tryLockWord so a
    // nonblocking poll never hangs behind a blocking reader/writer.
    if (num_locked > 1) {
        var a: usize = 1;
        while (a < num_locked) : (a += 1) {
            const key = locked_buf[a];
            var b: usize = a;
            while (b > 0 and @intFromPtr(locked_buf[b - 1]) > @intFromPtr(key)) : (b -= 1) {
                locked_buf[b] = locked_buf[b - 1];
            }
            locked_buf[b] = key;
        }
    }
    var actual_locked: usize = 0;
    for (0..num_locked) |i| {
        if (has_zero_clock) {
            if (tryLockWord(&locked_buf[i].rd_lock)) {
                locked_buf[actual_locked] = locked_buf[i];
                actual_locked += 1;
            }
        } else {
            lockWord(&locked_buf[i].rd_lock);
            locked_buf[actual_locked] = locked_buf[i];
            actual_locked += 1;
        }
    }
    num_locked = actual_locked;

    if (num_wr_locked > 1) {
        var a: usize = 1;
        while (a < num_wr_locked) : (a += 1) {
            const key = wr_locked_buf[a];
            var b: usize = a;
            while (b > 0 and @intFromPtr(wr_locked_buf[b - 1]) > @intFromPtr(key)) : (b -= 1) {
                wr_locked_buf[b] = wr_locked_buf[b - 1];
            }
            wr_locked_buf[b] = key;
        }
    }
    var actual_wr_locked: usize = 0;
    for (0..num_wr_locked) |i| {
        if (has_zero_clock) {
            if (tryLockWord(&wr_locked_buf[i].wr_lock)) {
                wr_locked_buf[actual_wr_locked] = wr_locked_buf[i];
                actual_wr_locked += 1;
            }
        } else {
            lockWord(&wr_locked_buf[i].wr_lock);
            wr_locked_buf[actual_wr_locked] = wr_locked_buf[i];
            actual_wr_locked += 1;
        }
    }
    num_wr_locked = actual_wr_locked;

    const has_stdin_lock = has_stdin and (!has_limit or tryLockWord(&peek.lock));

    if (mode == .blocking) {
        for (locked_buf[0..num_locked]) |sk| endAsyncPoll(&sk.rd_poll);
        for (wr_locked_buf[0..num_wr_locked]) |sk| endAsyncPoll(&sk.wr_poll);
        if (has_stdin_lock) endAsyncPoll(&peek.poll);
    }

    // Pre-probe each unique `.connecting` TCP socket ONCE before evaluating any slots,
    // so POLLIN|POLLOUT or duplicate subscriptions never drop a connect_subtask while
    // another slot still holds its handle, and claim conn_lock/conn_waiting ownership
    // for still-pending connects.
    for (0..nsubscriptions) |i| {
        const sk = slots[i].sock orelse continue;
        if (sk.kind != .tcp_socket or sk.state != .connecting or sk.connect_subtask < 0) continue;
        if (mode != .blocking and sk.conn_poll != null) continue;
        var seen = false;
        for (0..i) |prev| {
            if (slots[prev].sock == sk) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        const cerr = finishPendingTcpConnect(sk, false);
        if (cerr == .INPROGRESS and sk.connect_subtask >= 0 and !sk.conn_waiting) {
            if (tryLockWord(&sk.conn_lock)) {
                sk.conn_waiting = true;
                conn_owned_buf[num_conn_owned] = sk;
                num_conn_owned += 1;
            }
        }
    }

    var any_fd_ready = false;
    var num_pending_fd: usize = 0;

    // Pass 1: Evaluate immediate readiness & start non-blocking async socket probes.
    for (0..nsubscriptions) |i| {
        const sub = subs[i];
        switch (sub.u.tag) {
            .CLOCK => {
                const cs = sub.u.u.clock;
                const rel = clockRelativeTimeoutNs(cs.id, cs.timeout, (cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0);
                slots[i].kind = .clock;
                slots[i].clock_rel_ns = rel;
                if (rel == 0) {
                    has_zero_clock = true;
                    slots[i].ready = true;
                }
            },
            .FD_READ => {
                if (isStdinRead(sub) and isStdStream(0)) {
                    if (!has_stdin_lock) {
                        slots[i].kind = .inactive;
                    } else if (peek.poll) |other| {
                        slots[i].waitForOther(other);
                    } else if (peek.ready()) {
                        slots[i].kind = .immediate;
                        slots[i].ready = true;
                        slots[i].ev_nbytes = peek.end - peek.start;
                        any_fd_ready = true;
                    } else {
                        // This stays in progress if it does not finish, so the slot does not own it.
                        slots[i].kind = .stdin;
                        slots[i].waitable = peek.stream;
                        num_pending_fd += 1;
                    }
                    continue;
                }
                const sk = slots[i].sock orelse {
                    const ev = evalNonSocketFdPoll(sub.userdata, .FD_READ, sub.u.u.fd_read.fd) orelse {
                        slots[i].kind = .inactive;
                        continue;
                    };
                    slots[i].kind = .immediate;
                    slots[i].ready = true;
                    slots[i].ev_err = ev.@"error";
                    slots[i].ev_nbytes = ev.fd_readwrite.nbytes;
                    slots[i].ev_flags = ev.fd_readwrite.flags;
                    any_fd_ready = true;
                    continue;
                };
                // On 0ms polls where another thread holds rd_lock, treat as not ready without blocking.
                var have_rd_lock = !has_zero_clock;
                if (has_zero_clock) {
                    for (0..num_locked) |k| {
                        if (locked_buf[k] == sk) {
                            have_rd_lock = true;
                            break;
                        }
                    }
                }
                if (!have_rd_lock) {
                    slots[i].kind = .inactive;
                    continue;
                }
                if (if (sk.state == .connecting) sk.conn_poll else sk.rd_poll) |other| {
                    slots[i].waitForOther(other);
                    continue;
                }

                if (sk.kind == .udp_socket) {
                    if (sk.rd_closed) {
                        slots[i].kind = .immediate;
                        slots[i].ready = true;
                        slots[i].ev_flags = if (sk.wr_closed) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                        any_fd_ready = true;
                    } else if (sk.has_pending_udp) {
                        slots[i].kind = .immediate;
                        slots[i].ready = true;
                        slots[i].ev_nbytes = sk.pending_udp_len;
                        any_fd_ready = true;
                    } else if (sk.pending_udp_err != 0) {
                        slots[i].kind = .immediate;
                        slots[i].ready = true;
                        slots[i].ev_err = @fromBackingInt(sk.pending_udp_err);
                        any_fd_ready = true;
                    } else if (!sk.udp_bound) {
                        slots[i].kind = .inactive;
                    } else {
                        var existing_w: i32 = -1;
                        for (0..i) |prev| {
                            if (slots[prev].sock == sk and slots[prev].kind == .udp_recv and slots[prev].waitable >= 0) {
                                existing_w = slots[prev].waitable;
                                break;
                            }
                        }
                        if (existing_w >= 0) {
                            slots[i].kind = .udp_recv;
                            slots[i].waitable = existing_w;
                            slots[i].owns_waitable = false;
                        } else {
                            sk.udp_recv_ret = @splat(0);
                            const cs = sockets_types.@"[method]udp-socket.receive"(sk.handle, &sk.udp_recv_ret);
                            const ustatus: u32 = @bitCast(cs);
                            if ((ustatus & 0xf) == 2) {
                                const derr = decodeUdpRecvRet(sk);
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_err = derr;
                                slots[i].ev_nbytes = if (derr == .SUCCESS) sk.pending_udp_len else 0;
                                any_fd_ready = true;
                            } else {
                                slots[i].kind = .udp_recv;
                                slots[i].waitable = @intCast(ustatus >> 4);
                                slots[i].owns_waitable = true;
                                num_pending_fd += 1;
                            }
                        }
                    }
                } else {
                    // TCP FD_READ
                    switch (sk.state) {
                        .listening => {
                            if (sk.pending_accept_handle >= 0) {
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_nbytes = 1;
                                any_fd_ready = true;
                            } else if (sk.listen_eof or sk.listen_stream < 0) {
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                                any_fd_ready = true;
                            } else {
                                var existing_w: i32 = -1;
                                for (0..i) |prev| {
                                    if (slots[prev].sock == sk and slots[prev].kind == .tcp_accept and slots[prev].waitable >= 0) {
                                        existing_w = slots[prev].waitable;
                                        break;
                                    }
                                }
                                if (existing_w >= 0) {
                                    slots[i].kind = .tcp_accept;
                                    slots[i].waitable = existing_w;
                                    slots[i].owns_waitable = false;
                                } else {
                                    const rc = stream_tcp_socket.@"read-async"(sk.listen_stream, @ptrCast(&sk.pending_accept_slot), 1);
                                    if (@as(u32, @truncate(rc)) == BLOCKED) {
                                        slots[i].kind = .tcp_accept;
                                        slots[i].waitable = sk.listen_stream;
                                        slots[i].owns_waitable = true;
                                        num_pending_fd += 1;
                                    } else {
                                        applyTcpAcceptCompletion(sk, @truncate(rc));
                                        slots[i].kind = .immediate;
                                        slots[i].ready = true;
                                        slots[i].ev_nbytes = if (sk.pending_accept_handle >= 0) 1 else 0;
                                        slots[i].ev_flags = if (sk.listen_eof and sk.pending_accept_handle < 0) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                        any_fd_ready = true;
                                    }
                                }
                            }
                        },
                        .connected => {
                            if (sk.peek_len > 0) {
                                // Top up buffer non-blockingly so FIONREAD/MSG_PEEK observe newly arrived chunks.
                                if (sk.peek_len < sk.rx_buf.len and !sk.rd_eof) {
                                    topUpTcpRxBufNonBlocking(sk);
                                }
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_nbytes = sk.peek_len;
                                any_fd_ready = true;
                            } else if (sk.rd_eof) {
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_err = if (sk.rd_err != 0) @fromBackingInt(sk.rd_err) else .SUCCESS;
                                // Only report HANGUP when both halves are closed or an error occurred;
                                // a peer FIN (rd_eof with !wr_closed) must keep POLLOUT usable.
                                slots[i].ev_flags = if (sk.wr_closed or sk.rd_err != 0) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                any_fd_ready = true;
                            } else {
                                var existing_w: i32 = -1;
                                for (0..i) |prev| {
                                    if (slots[prev].sock == sk and slots[prev].kind == .tcp_recv and slots[prev].waitable >= 0) {
                                        existing_w = slots[prev].waitable;
                                        break;
                                    }
                                }
                                if (existing_w >= 0) {
                                    slots[i].kind = .tcp_recv;
                                    slots[i].waitable = existing_w;
                                    slots[i].owns_waitable = false;
                                } else {
                                    ensureTcpRecvStream(sk);
                                    if (sk.recv_stream < 0) {
                                        slots[i].kind = .immediate;
                                        slots[i].ready = true;
                                        slots[i].ev_flags = if (sk.wr_closed) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                        any_fd_ready = true;
                                    } else {
                                        const rc = stream_u8.@"read-async"(sk.recv_stream, &sk.rx_buf, sk.rx_buf.len);
                                        if (@as(u32, @truncate(rc)) == BLOCKED) {
                                            slots[i].kind = .tcp_recv;
                                            slots[i].waitable = sk.recv_stream;
                                            slots[i].owns_waitable = true;
                                            num_pending_fd += 1;
                                        } else {
                                            applyTcpRecvCompletion(sk, @truncate(rc));
                                            slots[i].kind = .immediate;
                                            slots[i].ready = true;
                                            slots[i].ev_nbytes = sk.peek_len;
                                            slots[i].ev_err = if (sk.peek_len == 0 and sk.rd_err != 0) @fromBackingInt(sk.rd_err) else .SUCCESS;
                                            slots[i].ev_flags = if (sk.peek_len == 0 and sk.rd_eof and (sk.wr_closed or sk.rd_err != 0)) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                            any_fd_ready = true;
                                        }
                                    }
                                }
                            }
                        },
                        .connecting => {
                            var owned_here = false;
                            for (0..num_conn_owned) |k| {
                                if (conn_owned_buf[k] == sk) {
                                    owned_here = true;
                                    break;
                                }
                            }
                            if (owned_here and sk.connect_subtask >= 0) {
                                var dup_conn = false;
                                for (0..i) |prev| {
                                    if (slots[prev].sock == sk and
                                        (slots[prev].kind == .tcp_connect_read or slots[prev].kind == .tcp_connect_write) and
                                        slots[prev].waitable == sk.connect_subtask)
                                    {
                                        dup_conn = true;
                                        break;
                                    }
                                }
                                slots[i].kind = .tcp_connect_read;
                                slots[i].waitable = sk.connect_subtask;
                                slots[i].owns_waitable = false; // never cancel connect_subtask
                                if (!dup_conn) num_pending_fd += 1;
                            } else {
                                slots[i].kind = .inactive;
                            }
                        },
                        .unbound, .bound, .closed => {
                            slots[i].kind = .immediate;
                            slots[i].ready = true;
                            slots[i].ev_err = if (sk.pending_error != 0) @fromBackingInt(sk.pending_error) else .SUCCESS;
                            slots[i].ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                            any_fd_ready = true;
                        },
                    }
                }
            },
            .FD_WRITE => {
                const sk = slots[i].sock orelse {
                    const ev = evalNonSocketFdPoll(sub.userdata, .FD_WRITE, sub.u.u.fd_write.fd) orelse {
                        slots[i].kind = .inactive;
                        continue;
                    };
                    slots[i].kind = .immediate;
                    slots[i].ready = true;
                    slots[i].ev_err = ev.@"error";
                    slots[i].ev_nbytes = ev.fd_readwrite.nbytes;
                    slots[i].ev_flags = ev.fd_readwrite.flags;
                    any_fd_ready = true;
                    continue;
                };
                if (if (sk.state == .connecting) sk.conn_poll else sk.wr_poll) |other| {
                    slots[i].waitForOther(other);
                } else if (sk.kind == .udp_socket) {
                    slots[i].kind = .immediate;
                    slots[i].ready = true;
                    if (sk.wr_closed) {
                        slots[i].ev_err = .PIPE;
                        slots[i].ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                    } else {
                        slots[i].ev_nbytes = 65536;
                    }
                    any_fd_ready = true;
                } else {
                    switch (sk.state) {
                        .connecting => {
                            var owned_here = false;
                            for (0..num_conn_owned) |k| {
                                if (conn_owned_buf[k] == sk) {
                                    owned_here = true;
                                    break;
                                }
                            }
                            if (owned_here and sk.connect_subtask >= 0) {
                                var dup_conn = false;
                                for (0..i) |prev| {
                                    if (slots[prev].sock == sk and
                                        (slots[prev].kind == .tcp_connect_read or slots[prev].kind == .tcp_connect_write) and
                                        slots[prev].waitable == sk.connect_subtask)
                                    {
                                        dup_conn = true;
                                        break;
                                    }
                                }
                                slots[i].kind = .tcp_connect_write;
                                slots[i].waitable = sk.connect_subtask;
                                slots[i].owns_waitable = false;
                                if (!dup_conn) num_pending_fd += 1;
                            } else {
                                slots[i].kind = .inactive;
                            }
                        },
                        .connected => {
                            if (sk.wr_closed) {
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_err = if (sk.wr_err != 0) @fromBackingInt(sk.wr_err) else .PIPE;
                                slots[i].ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                                any_fd_ready = true;
                            } else if (sk.wr_backpressure and sk.send_stream >= 0) {
                                var have_wr_lock = !has_zero_clock;
                                if (has_zero_clock) {
                                    for (0..num_wr_locked) |k| {
                                        if (wr_locked_buf[k] == sk) {
                                            have_wr_lock = true;
                                            break;
                                        }
                                    }
                                }
                                if (!have_wr_lock) {
                                    slots[i].kind = .inactive;
                                    continue;
                                }
                                var existing_w: i32 = -1;
                                for (0..i) |prev| {
                                    if (slots[prev].sock == sk and slots[prev].kind == .tcp_write_probe and slots[prev].waitable >= 0) {
                                        existing_w = slots[prev].waitable;
                                        break;
                                    }
                                }
                                if (existing_w >= 0) {
                                    slots[i].kind = .tcp_write_probe;
                                    slots[i].waitable = existing_w;
                                    slots[i].owns_waitable = false;
                                } else {
                                    var dummy: [1]u8 = .{0};
                                    const rc = stream_u8.@"write-async"(sk.send_stream, &dummy, 0);
                                    if (@as(u32, @truncate(rc)) == BLOCKED) {
                                        slots[i].kind = .tcp_write_probe;
                                        slots[i].waitable = sk.send_stream;
                                        slots[i].owns_waitable = true;
                                        num_pending_fd += 1;
                                    } else {
                                        const status = rc & 0xf;
                                        slots[i].kind = .immediate;
                                        slots[i].ready = true;
                                        if (status == 1) {
                                            slots[i].ev_err = finishTcpSendStreamOnDrop(sk);
                                            slots[i].ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                                        } else {
                                            sk.wr_backpressure = false;
                                            slots[i].ev_nbytes = 4096;
                                        }
                                        any_fd_ready = true;
                                    }
                                }
                            } else {
                                var have_wr_lock = !has_zero_clock;
                                if (has_zero_clock) {
                                    for (0..num_wr_locked) |k| {
                                        if (wr_locked_buf[k] == sk) {
                                            have_wr_lock = true;
                                            break;
                                        }
                                    }
                                }
                                if (!have_wr_lock) {
                                    slots[i].kind = .inactive;
                                    continue;
                                }
                                slots[i].kind = .immediate;
                                slots[i].ready = true;
                                slots[i].ev_nbytes = 4096;
                                any_fd_ready = true;
                            }
                        },
                        .listening => {
                            // A healthy listening socket is not writable and not hung up.
                            slots[i].kind = .inactive;
                        },
                        .unbound, .bound, .closed => {
                            slots[i].kind = .immediate;
                            slots[i].ready = true;
                            slots[i].ev_err = if (sk.pending_error != 0) @fromBackingInt(sk.pending_error) else .SUCCESS;
                            slots[i].ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                            any_fd_ready = true;
                        },
                    }
                }
            },
        }
    }

    // If an immediate fd is ready or a 0ms timeout was requested, do one non-blocking
    // waitableSetPoll sweep on any started socket waitables so already-queued host data
    // is observed before cancelling.
    const is_done = any_fd_ready or has_zero_clock;
    if (is_done) {
        if (num_pending_fd > 0) {
            const ws = waitable_set.new();
            joinPendingPollWaitables(slots, ws);
            var payload: [2]i32 = .{ 0, 0 };
            while (true) {
                const ev = waitableSetPoll(ws, &payload);
                if (ev == 0) break;
                _ = dispatchPollWaitableEvent(slots, ws, ev, payload);
            }
            detachPollWaitables(slots);
            waitable_set.drop(ws);
        }
        cancelUnfinishedPollWaitables(slots);
    }
    return .{
        .subs = all_subs,
        .slots = slots,
        .locked = locked_buf[0..num_locked],
        .wr_locked = wr_locked_buf[0..num_wr_locked],
        .conn_owned = conn_owned_buf[0..num_conn_owned],
        .has_stdin_lock = has_stdin_lock,
        .has_clock = has_clock,
        .is_done = is_done,
        .num_pending_fd = num_pending_fd,
    };
}

fn waitStartedPoll(
    started: *const StartedPoll,
    extra: []PollWaitable,
    events: [*]wasi.event_t,
    nevents: *usize,
) wasi.errno_t {
    const subs = started.subs.ptr;
    const nsubscriptions = started.subs.len;
    const slots = started.slots;

    // Check if there are only inactive sockets (e.g. unbound UDP or listening FD_WRITE) and no clocks.
    if (started.num_pending_fd == 0 and !started.has_clock and extra.len == 0)
        return pollNothing(subs, nsubscriptions, events, nevents);

    // Pass 2: Block on waitable_set combining socket waitables and clock deadlines.
    const ws = waitable_set.new();
    var immediate_clock = false;
    for (0..nsubscriptions) |i| {
        if (slots[i].kind == .clock) {
            const cs = subs[i].u.u.clock;
            const is_abstime = (cs.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0;
            const callstatus = startClockWait(cs.id, cs.timeout, is_abstime);
            const ustatus: u32 = @bitCast(callstatus);
            if ((ustatus & 0xf) == 2) {
                slots[i].ready = true;
                immediate_clock = true;
            } else {
                slots[i].waitable = @intCast(ustatus >> 4);
                slots[i].owns_waitable = true;
            }
        }
    }

    joinPendingPollWaitables(slots, ws);
    for (extra) |item| waitable.join(item.waitable, ws);

    // Attach shutdown wake futures for pending read/write slots when cooperative threads are active.
    if (!immediate_clock and globalState().fd_lock_wait_fn != null) {
        for (slots) |*slot| {
            if (slot.ready or !slot.owns_waitable or slot.waitable < 0) continue;
            const sk = slot.sock orelse continue;
            switch (slot.kind) {
                .tcp_recv, .tcp_accept, .udp_recv => attachPollWakeFuture(slot, ws, &sk.rd_wake_tx),
                .tcp_write_probe => attachPollWakeFuture(slot, ws, &sk.wr_wake_tx),
                else => {},
            }
        }
    }

    var payload: [2]i32 = .{ 0, 0 };
    if (!immediate_clock) {
        const active_task = getActiveTask();
        var got_completion = false;
        while (!got_completion) {
            var ev: i32 = 0;
            if (active_task) |task| {
                const prev_ws = task.waitable_set;
                task.waitable_set = ws;
                task.suspendTask();
                defer {
                    task.resumeTask();
                    task.waitable_set = prev_ws;
                }
                ev = waitableSetWait(ws, &payload);
            } else {
                ev = waitableSetWait(ws, &payload);
            }
            if (ev != 0 and (dispatchPollWaitable(extra, ev, payload) or
                dispatchPollWaitableEvent(slots, ws, ev, payload)))
            {
                got_completion = true;
            }
        }
    }

    // Drain any simultaneous ready events without blocking.
    while (true) {
        const ev = waitableSetPoll(ws, &payload);
        if (ev == 0) break;
        if (dispatchPollWaitable(extra, ev, payload)) continue;
        _ = dispatchPollWaitableEvent(slots, ws, ev, payload);
    }

    for (extra) |item| waitable.join(item.waitable, 0);
    detachPollWaitables(slots);
    detachAndCleanupPollWakeFutures(slots);
    waitable_set.drop(ws);
    cancelUnfinishedPollWaitables(slots);

    nevents.* = emitReadyPollEvents(subs, slots, events);
    return .SUCCESS;
}

/// A wait for descriptors that does not block. Between `start` and `finish`, the component can return to
/// the host, and other tasks can run. Its operations have no locks, so everything else that uses one of its
/// descriptors calls `endAsyncPoll` first.
pub const AsyncPoll = extern struct {
    /// Called through a pointer, so that programs without such waits do not contain the code.
    end_fn: *const fn (*?*AsyncPoll) callconv(.c) void = &endByOther,
    next: ?*AsyncPoll = null,
    len: usize,
    capacity: usize,
    subs: [*]wasi.subscription_t,
    slots: [*]PollSlot,
    events: [*]wasi.event_t,
    /// For the caller of `create`.
    context: ?*anyopaque = null,
    context_len: usize = 0,
    waitable_set: i32 = 0,
    /// An event of an operation of this wait that was delivered, or 0.
    event: i32 = 0,
    payload: [2]i32 = .{ 0, 0 },
    /// A future that gives the waiting task an event, or -1.
    wake_rx: i32 = -1,
    wake_byte: u8 = 0,
    has_ended: bool = false,

    const alignment: std.mem.Alignment = .@"8";
    comptime {
        for ([_]type{ AsyncPoll, wasi.subscription_t, PollSlot, wasi.event_t }) |T| {
            std.debug.assert(@alignOf(T) <= alignment.toByteUnits());
        }
        // The items are in arrays behind each other. This is 4 for the tests on x86.
        for ([_]type{ wasi.subscription_t, PollSlot, wasi.event_t }) |T| {
            std.debug.assert(@sizeOf(T) % @alignOf(u64) == 0);
        }
    }
    const header_size = alignment.forward(@sizeOf(AsyncPoll));
    const item_size = @sizeOf(wasi.subscription_t) + @sizeOf(PollSlot) + @sizeOf(wasi.event_t) +
        3 * @sizeOf(*SocketState);

    /// The caller has to set `subs` and `len`. The subscriptions must not have clocks.
    pub fn create(capacity: usize) error{OutOfMemory}!*AsyncPoll {
        const size = std.math.mul(usize, capacity, item_size) catch return error.OutOfMemory;
        const memory = try std.heap.wasm_allocator.alignedAlloc(
            u8,
            alignment,
            std.math.add(usize, header_size, size) catch return error.OutOfMemory,
        );
        const poll: *AsyncPoll = @ptrCast(memory.ptr);
        const subs: [*]wasi.subscription_t = @ptrCast(@alignCast(memory.ptr + header_size));
        const slots: [*]PollSlot = @ptrCast(@alignCast(subs + capacity));
        poll.* = .{
            .len = 0,
            .capacity = capacity,
            .subs = subs,
            .slots = slots,
            .events = @ptrCast(@alignCast(slots + capacity)),
        };
        return poll;
    }

    pub fn destroy(poll: *AsyncPoll) void {
        const memory: [*]align(alignment.toByteUnits()) u8 = @ptrCast(@alignCast(poll));
        std.heap.wasm_allocator.free(memory[0 .. header_size + poll.capacity * item_size]);
    }

    /// Starts to wait, and adds what has to be waited for to `set`. If this returns true, something is
    /// ready already, so there is nothing to wait for.
    pub fn start(poll: *AsyncPoll, set: i32, poll_now: bool) bool {
        const slots = poll.slots[0..poll.len];
        const sockets: [*]*SocketState = @ptrCast(@alignCast(poll.events + poll.capacity));
        poll.waitable_set = set;
        poll.has_ended = false;
        // `startPoll` can switch to another thread that ends a wait which a slot already refers to, so that
        // has to find this one. `startPoll` initializes the slots before it can do that.
        const gs = globalState();
        poll.next = gs.async_polls;
        gs.async_polls = poll;
        const started = startPoll(
            poll.subs[0..poll.len],
            slots,
            sockets[0..poll.capacity],
            sockets[poll.capacity..][0..poll.capacity],
            sockets[2 * poll.capacity ..][0..poll.capacity],
            .async,
            poll_now,
        );
        if (started.is_done) {
            poll.has_ended = true;
        } else {
            joinPendingPollWaitables(slots, set);
            poll.setOwner(null, poll);
        }
        started.unlock();
        return started.is_done;
    }

    /// Ends the wait. `event` is an event of the waitable set, or 0. Returns whether it was for this wait.
    /// The caller has to call `destroy` after it has used the events.
    pub fn finish(poll: *AsyncPoll, event: i32, payload: [2]i32, events: *[]const wasi.event_t) bool {
        const gs = globalState();
        const slots = poll.slots[0..poll.len];
        const woke = event != 0 and payload[0] == poll.wake_rx;
        var is_own = woke;
        if (event != 0 and !woke and !poll.has_ended) {
            for (slots) |slot| {
                if (slot.waitable == payload[0]) is_own = true;
            }
            if (is_own) {
                // While this waits for the lock, another thread can call `end`, which must not cancel the
                // operation that has completed.
                poll.event = event;
                poll.payload = payload;
            }
        }
        lockWord(&gs.async_poll_lock);
        poll.end();
        if (poll.wake_rx >= 0) {
            waitable.join(poll.wake_rx, 0);
            if (!woke) _ = futureU8CancelRead(poll.wake_rx);
            future_u8.@"drop-readable"(poll.wake_rx);
            poll.wake_rx = -1;
        }
        var link: *?*AsyncPoll = &gs.async_polls;
        while (link.* != poll) link = &link.*.?.next;
        link.* = poll.next;
        unlockWord(&gs.async_poll_lock);

        events.* = poll.events[0..emitReadyPollEvents(poll.subs, slots, poll.events)];
        releasePollSockets(slots);
        return is_own;
    }

    /// Sets the owner of everything that this wait uses, if it is `old`. That includes sockets that can't
    /// become ready, because something else can change that.
    fn setOwner(poll: *AsyncPoll, old: ?*AsyncPoll, new: ?*AsyncPoll) void {
        for (poll.subs[0..poll.len], poll.slots[0..poll.len]) |sub, slot| {
            switch (slot.kind) {
                .stdin => replaceOwner(&globalState().stdin_peek.poll, old, new),
                .tcp_recv, .tcp_accept, .udp_recv, .tcp_write_probe, .tcp_connect_read, .tcp_connect_write, .inactive => {
                    const sk = slot.sock orelse continue;
                    replaceOwner(if (sub.u.tag == .FD_READ) &sk.rd_poll else &sk.wr_poll, old, new);
                    // The kind changes when a connection is ready.
                    if (new == null or slot.kind == .tcp_connect_read or slot.kind == .tcp_connect_write)
                        replaceOwner(&sk.conn_poll, old, new);
                },
                .clock, .immediate, .other_poll => {},
            }
        }
    }

    fn replaceOwner(owner: *?*AsyncPoll, old: ?*AsyncPoll, new: ?*AsyncPoll) void {
        if (owner.* == old) owner.* = new;
    }

    /// Completes or cancels the operations. What they have read already stays in the sockets. Requires
    /// `async_poll_lock`.
    fn end(poll: *AsyncPoll) void {
        if (poll.has_ended) return;
        poll.has_ended = true;
        const slots = poll.slots[0..poll.len];
        if (poll.event != 0) _ = dispatchPollWaitableEvent(slots, poll.waitable_set, poll.event, poll.payload);
        detachPollWaitables(slots);
        detachAndCleanupPollWakeFutures(slots);
        cancelUnfinishedPollWaitables(slots);
        poll.setOwner(poll, null);

        var it = globalState().async_polls;
        while (it) |other| : (it = other.next) {
            for (other.slots[0..other.len]) |slot| {
                if (slot.other_poll == poll) {
                    other.wake();
                    break;
                }
            }
        }
    }

    /// Gives the task that waits an event.
    fn wake(poll: *AsyncPoll) void {
        if (poll.has_ended or poll.wake_rx >= 0) return;
        const pair = future_u8.new();
        poll.wake_rx = @bitCast(@as(u32, @truncate(pair)));
        const tx: i32 = @bitCast(@as(u32, @truncate(pair >> 32)));
        _ = future_u8.@"read-async"(poll.wake_rx, &poll.wake_byte);
        waitable.join(poll.wake_rx, poll.waitable_set);
        const dummy: u8 = 0;
        _ = future_u8.@"write-async"(tx, &dummy);
        future_u8.@"drop-writable"(tx);
    }

    fn endByOther(owner: *?*AsyncPoll) callconv(.c) void {
        if (comptime builtin.os.tag != .wasip3) unreachable;
        const lock = &globalState().async_poll_lock;
        lockWord(lock);
        defer unlockWord(lock);
        // Another thread can have ended it while this one waited for the lock.
        const poll = owner.* orelse return;
        poll.wake();
        poll.end();
        // The caller is about to change what these say.
        for (poll.slots[0..poll.len]) |*slot| slot.ready = false;
    }
};

/// Has to be called with the lock, before an operation on the same direction of a socket or on standard
/// input, because a waitable can only have one operation. The task that waits gets an event.
fn endAsyncPoll(owner: *?*AsyncPoll) void {
    if (owner.*) |poll| poll.end_fn(owner);
}

fn applyTcpRecvCompletion(sk: *SocketState, rc: u32) void {
    const status = rc & 0xf;
    const count: usize = @intCast(rc >> 4);
    if (count > 0) {
        sk.peek_head = 0;
        sk.peek_len = count;
    }
    if (status == 1) {
        finishTcpRecvStream(sk);
    }
}

fn applyTcpAcceptCompletion(sk: *SocketState, rc: u32) void {
    const status = rc & 0xf;
    const count: usize = @intCast(rc >> 4);
    if (count > 0) {
        sk.pending_accept_handle = sk.pending_accept_slot;
        sk.pending_accept_slot = -1;
    }
    if (status == 1) {
        sk.listen_eof = true;
    }
}

fn joinPendingPollWaitables(slots: []PollSlot, ws: i32) void {
    for (slots, 0..) |slot, i| {
        if (slot.waitable < 0 or slot.ready) continue;
        // Join each unique waitable handle only once.
        var already_joined = false;
        for (0..i) |prev| {
            if (slots[prev].waitable == slot.waitable and !slots[prev].ready) {
                already_joined = true;
                break;
            }
        }
        if (!already_joined) {
            waitable.join(slot.waitable, ws);
        }
    }
}

fn detachPollWaitables(slots: []PollSlot) void {
    for (slots, 0..) |slot, i| {
        if (slot.waitable < 0) continue;
        var already_detached = false;
        for (0..i) |prev| {
            if (slots[prev].waitable == slot.waitable) {
                already_detached = true;
                break;
            }
        }
        if (!already_detached) {
            waitable.join(slot.waitable, 0);
        }
    }
}

fn dispatchPollWaitableEvent(slots: []PollSlot, ws: i32, ev: i32, payload: [2]i32) bool {
    const handle = payload[0];
    const code: u32 = @bitCast(payload[1]);
    if (ev == @backingInt(EventCode.subtask) and (code & 0xf) != 2) {
        return false; // intermediate STARTING/STARTED state
    }
    if (ev == @backingInt(EventCode.future_read)) {
        for (slots) |*slot| {
            if (slot.wake_rx == handle) {
                slot.woke = true;
                return true;
            }
        }
        return false;
    }

    var any_ready = false;
    var processed_owner = false;
    var started_recv_on_connect = false;
    for (slots) |*slot| {
        if (slot.waitable != handle or slot.ready) continue;
        switch (slot.kind) {
            .clock => {
                if (ev == @backingInt(EventCode.subtask)) {
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        subtask.drop(handle);
                        processed_owner = true;
                    }
                    slot.ready = true;
                    slot.ev_err = .SUCCESS;
                    slot.waitable = -1;
                    slot.owns_waitable = false;
                    any_ready = true;
                }
            },
            .tcp_recv => {
                if (ev == @backingInt(EventCode.stream_read)) {
                    const sk = slot.sock.?;
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        applyTcpRecvCompletion(sk, code);
                        processed_owner = true;
                    }
                    slot.ready = true;
                    slot.ev_nbytes = sk.peek_len;
                    slot.ev_err = if (sk.peek_len == 0 and sk.rd_err != 0) @fromBackingInt(sk.rd_err) else .SUCCESS;
                    slot.ev_flags = if (sk.peek_len == 0 and sk.rd_eof and (sk.wr_closed or sk.rd_err != 0)) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                    slot.waitable = -1;
                    slot.owns_waitable = false;
                    any_ready = true;
                }
            },
            .tcp_write_probe => {
                if (ev == @backingInt(EventCode.stream_write)) {
                    const sk = slot.sock.?;
                    const status = code & 0xf;
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        if (status == 1) {
                            _ = finishTcpSendStreamOnDrop(sk);
                        } else {
                            sk.wr_backpressure = false;
                        }
                        processed_owner = true;
                    }
                    slot.ready = true;
                    if (sk.wr_closed) {
                        slot.ev_err = if (sk.wr_err != 0) @fromBackingInt(sk.wr_err) else .PIPE;
                        slot.ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                    } else {
                        slot.ev_nbytes = 4096;
                    }
                    slot.waitable = -1;
                    slot.owns_waitable = false;
                    any_ready = true;
                }
            },
            .tcp_accept => {
                if (ev == @backingInt(EventCode.stream_read)) {
                    const sk = slot.sock.?;
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        applyTcpAcceptCompletion(sk, code);
                        processed_owner = true;
                    }
                    slot.ready = true;
                    slot.ev_nbytes = if (sk.pending_accept_handle >= 0) 1 else 0;
                    slot.ev_flags = if (sk.listen_eof and sk.pending_accept_handle < 0) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                    slot.waitable = -1;
                    slot.owns_waitable = false;
                    any_ready = true;
                }
            },
            .udp_recv => {
                if (ev == @backingInt(EventCode.subtask)) {
                    const sk = slot.sock.?;
                    var derr: wasi.errno_t = .SUCCESS;
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        subtask.drop(handle);
                        derr = decodeUdpRecvRet(sk);
                        processed_owner = true;
                    } else {
                        derr = if (sk.pending_udp_err != 0) @fromBackingInt(sk.pending_udp_err) else .SUCCESS;
                    }
                    slot.ready = true;
                    slot.ev_err = derr;
                    slot.ev_nbytes = if (derr == .SUCCESS) sk.pending_udp_len else 0;
                    slot.waitable = -1;
                    slot.owns_waitable = false;
                    any_ready = true;
                }
            },
            .stdin => {
                if (ev == @backingInt(EventCode.stream_read)) {
                    const peek = &globalState().stdin_peek;
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        peek.finish(code);
                        processed_owner = true;
                    }
                    slot.ready = true;
                    slot.ev_nbytes = peek.end - peek.start;
                    slot.waitable = -1;
                    any_ready = true;
                }
            },
            .tcp_connect_write, .tcp_connect_read => {
                if (ev == @backingInt(EventCode.subtask)) {
                    const sk = slot.sock.?;
                    if (!processed_owner) {
                        waitable.join(handle, 0);
                        subtask.drop(handle);
                        sk.connect_subtask = -1;
                        const cerr = socketResult20ToErrnoCtx(&sk.connect_ret, .connect, .connecting);
                        if (cerr == .SUCCESS) {
                            sk.state = .connected;
                            sk.pending_error = 0;
                        } else {
                            sk.state = .closed;
                            sk.pending_error = @backingInt(cerr);
                        }
                        processed_owner = true;
                    }
                    if (sk.pending_error != 0) {
                        slot.ready = true;
                        slot.ev_err = @fromBackingInt(sk.pending_error);
                        slot.ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                        slot.waitable = -1;
                        any_ready = true;
                    } else if (slot.kind == .tcp_connect_write) {
                        slot.ready = true;
                        slot.ev_err = .SUCCESS;
                        slot.ev_nbytes = 4096;
                        slot.waitable = -1;
                        any_ready = true;
                    } else {
                        // Successful connect does NOT imply POLLIN: transition to a live tcp_recv probe.
                        if (!started_recv_on_connect) {
                            if (sk.rd_closed) {
                                slot.ready = true;
                                slot.ev_flags = if (sk.wr_closed) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                slot.waitable = -1;
                                any_ready = true;
                            } else {
                                ensureTcpRecvStream(sk);
                                if (sk.recv_stream < 0) {
                                    slot.ready = true;
                                    slot.ev_flags = if (sk.wr_closed) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                    slot.waitable = -1;
                                    any_ready = true;
                                } else {
                                    const rc = stream_u8.@"read-async"(sk.recv_stream, &sk.rx_buf, sk.rx_buf.len);
                                    if (@as(u32, @truncate(rc)) == BLOCKED) {
                                        slot.kind = .tcp_recv;
                                        slot.waitable = sk.recv_stream;
                                        slot.owns_waitable = true;
                                        waitable.join(sk.recv_stream, ws);
                                        attachPollWakeFuture(slot, ws, &sk.rd_wake_tx);
                                        started_recv_on_connect = true;
                                    } else {
                                        applyTcpRecvCompletion(sk, @truncate(rc));
                                        slot.ready = true;
                                        slot.ev_nbytes = sk.peek_len;
                                        slot.ev_err = if (sk.peek_len == 0 and sk.rd_err != 0) @fromBackingInt(sk.rd_err) else .SUCCESS;
                                        slot.ev_flags = if (sk.peek_len == 0 and sk.rd_eof and (sk.wr_closed or sk.rd_err != 0)) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                                        slot.waitable = -1;
                                        any_ready = true;
                                    }
                                }
                            }
                        } else {
                            slot.kind = .tcp_recv;
                            slot.waitable = sk.recv_stream;
                            slot.owns_waitable = false;
                        }
                    }
                }
            },
            .immediate, .other_poll, .inactive => {},
        }
    }
    return any_ready;
}

fn cancelUnfinishedPollWaitables(slots: []PollSlot) void {
    for (slots) |*slot| {
        if (slot.ready or !slot.owns_waitable or slot.waitable < 0) continue;
        const h = slot.waitable;
        slot.owns_waitable = false;
        switch (slot.kind) {
            .clock => {
                _ = subtaskCancel(h);
                subtask.drop(h);
                slot.waitable = -1;
            },
            .tcp_recv => {
                const crc = streamU8CancelRead(h);
                const status = crc & 0xf;
                const count = crc >> 4;
                const sk = slot.sock.?;
                if (sk.rd_closed) {
                    if (sk.recv_stream >= 0) {
                        stream_u8.@"drop-readable"(sk.recv_stream);
                        sk.recv_stream = -1;
                    }
                    if (sk.recv_fut >= 0) {
                        future_tcp_recv.@"drop-readable"(sk.recv_fut);
                        sk.recv_fut = -1;
                    }
                    sk.peek_head = 0;
                    sk.peek_len = 0;
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .tcp_recv and !s2.ready) {
                            s2.ready = true;
                            s2.ev_nbytes = 0;
                            s2.ev_err = .SUCCESS;
                            s2.ev_flags = if (sk.wr_closed) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                        }
                    }
                } else if (count > 0 or status == 1) {
                    applyTcpRecvCompletion(sk, crc);
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .tcp_recv and !s2.ready) {
                            s2.ready = true;
                            s2.ev_nbytes = sk.peek_len;
                            s2.ev_err = if (sk.peek_len == 0 and sk.rd_err != 0) @fromBackingInt(sk.rd_err) else .SUCCESS;
                            s2.ev_flags = if (sk.peek_len == 0 and sk.rd_eof and (sk.wr_closed or sk.rd_err != 0)) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                        }
                    }
                }
            },
            .tcp_write_probe => {
                const crc = streamU8CancelWrite(h);
                const status = crc & 0xf;
                const sk = slot.sock.?;
                if (sk.wr_closed) {
                    _ = initiateTcpShutdownWr(sk);
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .tcp_write_probe and !s2.ready) {
                            s2.ready = true;
                            s2.ev_err = if (sk.wr_err != 0) @fromBackingInt(sk.wr_err) else .PIPE;
                            s2.ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                        }
                    }
                } else if (status != 2) {
                    if (status == 1) {
                        _ = finishTcpSendStreamOnDrop(sk);
                    } else {
                        sk.wr_backpressure = false;
                    }
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .tcp_write_probe and !s2.ready) {
                            s2.ready = true;
                            if (sk.wr_closed) {
                                s2.ev_err = if (sk.wr_err != 0) @fromBackingInt(sk.wr_err) else .PIPE;
                                s2.ev_flags = wasi.EVENT_FD_READWRITE_HANGUP;
                            } else {
                                s2.ev_nbytes = 4096;
                            }
                        }
                    }
                }
            },
            .tcp_accept => {
                const crc = streamTcpCancelRead(h);
                const status = crc & 0xf;
                const count = crc >> 4;
                if (count > 0 or status == 1) {
                    const sk = slot.sock.?;
                    applyTcpAcceptCompletion(sk, crc);
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .tcp_accept and !s2.ready) {
                            s2.ready = true;
                            s2.ev_nbytes = if (sk.pending_accept_handle >= 0) 1 else 0;
                            s2.ev_flags = if (sk.listen_eof and sk.pending_accept_handle < 0) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                        }
                    }
                }
            },
            .udp_recv => {
                const crc: u32 = @bitCast(subtaskCancel(h));
                subtask.drop(h);
                slot.waitable = -1;
                const sk = slot.sock.?;
                if (sk.rd_closed) {
                    if ((crc & 0xf) == 2) {
                        _ = decodeUdpRecvRet(sk);
                    }
                    if (sk.has_pending_udp) {
                        if (sk.pending_udp_len > 0) freeGuestSlice(@ptrFromInt(sk.pending_udp_ptr), sk.pending_udp_len);
                        sk.has_pending_udp = false;
                        sk.pending_udp_ptr = 0;
                        sk.pending_udp_len = 0;
                    }
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .udp_recv and !s2.ready) {
                            s2.ready = true;
                            s2.ev_err = .SUCCESS;
                            s2.ev_nbytes = 0;
                            s2.ev_flags = if (sk.wr_closed) wasi.EVENT_FD_READWRITE_HANGUP else 0;
                        }
                    }
                } else if ((crc & 0xf) == 2) {
                    const derr = decodeUdpRecvRet(sk);
                    for (slots) |*s2| {
                        if (s2.sock == sk and s2.kind == .udp_recv and !s2.ready) {
                            s2.ready = true;
                            s2.ev_err = derr;
                            s2.ev_nbytes = if (derr == .SUCCESS) sk.pending_udp_len else 0;
                        }
                    }
                }
            },
            .tcp_connect_read, .tcp_connect_write, .stdin, .immediate, .other_poll, .inactive => {},
        }
    }
}

fn emitReadyPollEvents(
    subs: [*]const wasi.subscription_t,
    slots: []const PollSlot,
    events: [*]wasi.event_t,
) usize {
    var out_idx: usize = 0;
    for (slots, 0..) |slot, i| {
        if (!slot.ready) continue;
        events[out_idx] = .{
            .userdata = subs[i].userdata,
            .@"error" = slot.ev_err,
            .type = subs[i].u.tag,
            .fd_readwrite = .{
                .nbytes = slot.ev_nbytes,
                .flags = slot.ev_flags,
            },
        };
        out_idx += 1;
    }
    return out_idx;
}

// ============================================================================
// Public WASI 0.3.0 Socket & DNS API (used by lib/c and std.Io.Threaded)
// ============================================================================

pub fn sockCreate(
    kind: FdKind,
    family: IpAddressFamily,
    nonblocking: bool,
    out_fd: *wasi.fd_t,
) wasi.errno_t {
    if (kind == .file) return .INVAL;
    const slot_idx = allocUserFdSlot() orelse return .MFILE;
    var published = false;
    defer if (!published) releaseUserFdSlot(slot_idx);

    var ret: [20]u8 align(4) = @splat(0);
    if (kind == .tcp_socket) {
        sockets_types.@"[static]tcp-socket.create"(@backingInt(family), &ret);
    } else {
        sockets_types.@"[static]udp-socket.create"(@backingInt(family), &ret);
    }
    if (ret[0] != 0) return socketResult20ToErrno(&ret);

    const handle = std.mem.readInt(i32, ret[4..8], .little);
    const sock = std.heap.wasm_allocator.create(SocketState) catch {
        if (kind == .tcp_socket) {
            sockets_types.@"[resource-drop]tcp-socket"(handle);
        } else {
            sockets_types.@"[resource-drop]udp-socket"(handle);
        }
        return .NOMEM;
    };
    sock.* = .{
        .ref_count = 1,
        .kind = kind,
        .family = family,
        .state = .unbound,
        .nonblocking = nonblocking,
        .handle = handle,
    };

    globalState().sock_ops = &sock_ops_impl;
    const entry = fdSlot(slot_idx).?;
    lockFdEntry(entry);
    entry.in_use = true;
    entry.reserved = false;
    entry.is_preopen = false;
    entry.append = false;
    entry.nonblocking = false;
    entry.kind = kind;
    entry.handle = handle;
    entry.sock = sock;
    unlockFdEntry(entry);
    published = true;
    out_fd.* = @intCast(slot_idx);
    return .SUCCESS;
}

pub fn sockBind(fd: wasi.fd_t, addr: IpSocketAddress) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    if (addr.family != sock.family) return .AFNOSUPPORT;
    const flat = flatIpSocketAddress(addr);
    var ret: [20]u8 align(4) = @splat(0);
    if (sock.kind == .tcp_socket) {
        sockets_types.@"[method]tcp-socket.bind"(
            sock.handle,
            flat[0],
            flat[1],
            flat[2],
            flat[3],
            flat[4],
            flat[5],
            flat[6],
            flat[7],
            flat[8],
            flat[9],
            flat[10],
            flat[11],
            &ret,
        );
        const err = socketResult20ToErrnoCtx(&ret, .bind, sock.state);
        if (err == .SUCCESS) sock.state = .bound;
        return err;
    } else {
        sockets_types.@"[method]udp-socket.bind"(
            sock.handle,
            flat[0],
            flat[1],
            flat[2],
            flat[3],
            flat[4],
            flat[5],
            flat[6],
            flat[7],
            flat[8],
            flat[9],
            flat[10],
            flat[11],
            &ret,
        );
        const err = socketResult20ToErrnoCtx(&ret, .bind, sock.state);
        if (err == .SUCCESS) {
            sock.state = .bound;
            sock.udp_bound = true;
            endAsyncPoll(&sock.rd_poll);
        }
        return err;
    }
}

fn clearPendingUdpCache(sock: *SocketState) void {
    if (sock.has_pending_udp) {
        if (sock.pending_udp_len > 0) {
            freeGuestSlice(@ptrFromInt(sock.pending_udp_ptr), sock.pending_udp_len);
        }
        sock.has_pending_udp = false;
        sock.pending_udp_ptr = 0;
        sock.pending_udp_len = 0;
    }
    sock.pending_udp_err = 0;
}

pub fn sockConnect(fd: wasi.fd_t, addr: IpSocketAddress) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    if (addr.family != sock.family) return .AFNOSUPPORT;

    if (sock.kind == .udp_socket) {
        lockWord(&sock.rd_lock);
        defer unlockWord(&sock.rd_lock);
        endAsyncPoll(&sock.rd_poll);

        const flat = flatIpSocketAddress(addr);
        var ret: [20]u8 align(4) = @splat(0);
        sockets_types.@"[method]udp-socket.connect"(
            sock.handle,
            flat[0],
            flat[1],
            flat[2],
            flat[3],
            flat[4],
            flat[5],
            flat[6],
            flat[7],
            flat[8],
            flat[9],
            flat[10],
            flat[11],
            &ret,
        );
        const err = socketResult20ToErrnoCtx(&ret, .connect, sock.state);
        if (err == .SUCCESS) {
            // Invalidate any prefetched datagram from a prior peer association.
            clearPendingUdpCache(sock);
            sock.udp_bound = true;
            sock.udp_connected = true;
            sock.state = .connected;
        }
        return err;
    }

    // TCP socket
    if (sock.state == .connecting) {
        const cerr = finishPendingTcpConnect(sock, !sock.nonblocking);
        if (cerr == .INPROGRESS) return .ALREADY;
        if (cerr == .SUCCESS) return .ISCONN;
        return cerr;
    }
    if (sock.state == .connected) return .ISCONN;
    if (sock.state == .listening) return .OPNOTSUPP;
    if (sock.state == .closed) return .INVAL;

    lockWord(&sock.conn_lock);
    if (sock.state != .unbound and sock.state != .bound) {
        const st = sock.state;
        unlockWord(&sock.conn_lock);
        return switch (st) {
            .connecting => .ALREADY,
            .connected => .ISCONN,
            .listening => .OPNOTSUPP,
            else => .INVAL,
        };
    }

    sock.connect_params = packTcpConnectParams(sock.handle, addr);
    sock.connect_ret = @splat(0);
    const cs = sockets_types.@"[method]tcp-socket.connect"(&sock.connect_params, &sock.connect_ret);
    const ustatus: u32 = @bitCast(cs);
    if ((ustatus & 0xf) == 2) {
        const err = socketResult20ToErrnoCtx(&sock.connect_ret, .connect, sock.state);
        if (err == .SUCCESS) {
            sock.state = .connected;
            sock.pending_error = 0;
        } else {
            sock.state = .closed;
            sock.pending_error = @backingInt(err);
        }
        unlockWord(&sock.conn_lock);
        return err;
    }

    const sub_h: i32 = @intCast(ustatus >> 4);
    sock.connect_subtask = sub_h;
    sock.state = .connecting;
    unlockWord(&sock.conn_lock);

    return finishPendingTcpConnect(sock, !sock.nonblocking);
}

pub fn sockDisconnect(fd: wasi.fd_t) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    if (sock.kind != .udp_socket) return .AFNOSUPPORT;
    if (!sock.udp_connected) return .SUCCESS;
    lockWord(&sock.rd_lock);
    defer unlockWord(&sock.rd_lock);
    endAsyncPoll(&sock.rd_poll);

    var ret: [20]u8 align(4) = @splat(0);
    sockets_types.@"[method]udp-socket.disconnect"(sock.handle, &ret);
    const err = socketResult20ToErrno(&ret);
    if (err == .SUCCESS) {
        clearPendingUdpCache(sock);
        sock.udp_connected = false;
        if (sock.state == .connected) sock.state = if (sock.udp_bound) .bound else .unbound;
    }
    return err;
}

pub fn sockListen(fd: wasi.fd_t, backlog: u64) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    if (sock.kind != .tcp_socket) return .OPNOTSUPP;
    if (sock.state == .listening) return .SUCCESS;
    if (backlog > 0) {
        var bret: [20]u8 align(4) = @splat(0);
        sockets_types.@"[method]tcp-socket.set-listen-backlog-size"(sock.handle, backlog, &bret);
        if (bret[0] != 0) {
            const bcode = bret[4];
            freeSocketErrorPayload(bret[4..20]);
            if (bcode != 1) { // ignore not-supported hint failure
                return socketErrorCodeToErrnoCtx(bcode, .listen, sock.state);
            }
        }
    }

    var ret: [20]u8 align(4) = @splat(0);
    sockets_types.@"[method]tcp-socket.listen"(sock.handle, &ret);
    if (ret[0] != 0) return socketResult20ToErrnoCtx(&ret, .listen, sock.state);
    sock.listen_stream = std.mem.readInt(i32, ret[4..8], .little);
    sock.state = .listening;
    return .SUCCESS;
}

pub fn sockAcceptAddr(
    fd: wasi.fd_t,
    flags: wasi.fdflags_t,
    out_fd: *wasi.fd_t,
    out_addr: ?*IpSocketAddress,
) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);
    return sockAcceptState(sock, flags, out_fd, out_addr);
}

pub fn sockSendTo(
    fd: wasi.fd_t,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    dest_addr: ?IpSocketAddress,
    out_written: *usize,
) wasi.errno_t {
    out_written.* = 0;
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);
    return sockSendState(sock, iovs, iovs_len, flags, dest_addr, out_written);
}

pub fn sockRecvFrom(
    fd: wasi.fd_t,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_read: *usize,
    out_flags: *SockMsgFlags,
    out_src_addr: ?*IpSocketAddress,
) wasi.errno_t {
    out_read.* = 0;
    out_flags.* = .{};
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);
    return sockRecvState(sock, iovs, iovs_len, flags, out_read, out_flags, out_src_addr);
}

pub fn sockShutdown(fd: wasi.fd_t, how: wasi.sdflags_t) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);
    return sockShutdownState(sock, how);
}

pub fn sockGetLocalAddr(fd: wasi.fd_t, out_addr: *IpSocketAddress) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    var ret: [36]u8 align(4) = @splat(0);
    if (sock.kind == .tcp_socket) {
        sockets_types.@"[method]tcp-socket.get-local-address"(sock.handle, &ret);
    } else {
        sockets_types.@"[method]udp-socket.get-local-address"(sock.handle, &ret);
    }
    if (ret[0] != 0) {
        const raw_code = ret[4];
        freeSocketErrorPayload(ret[4..20]);
        if (raw_code == 5) { // invalid-state (unbound): POSIX getsockname returns unspecified 0.0.0.0:0 / [::]:0
            out_addr.* = .{ .family = sock.family, .port = 0 };
            return .SUCCESS;
        }
        return socketErrorCodeToErrnoCtx(raw_code, .getsockname, sock.state);
    }
    out_addr.* = decodeIpSocketAddress(ret[4..36]);
    return .SUCCESS;
}

pub fn sockGetRemoteAddr(fd: wasi.fd_t, out_addr: *IpSocketAddress) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    if (sock.kind == .tcp_socket and sock.state == .connecting) {
        _ = finishPendingTcpConnect(sock, false);
    }

    var ret: [36]u8 align(4) = @splat(0);
    if (sock.kind == .tcp_socket) {
        sockets_types.@"[method]tcp-socket.get-remote-address"(sock.handle, &ret);
    } else {
        sockets_types.@"[method]udp-socket.get-remote-address"(sock.handle, &ret);
    }
    if (ret[0] != 0) {
        const raw_code = ret[4];
        freeSocketErrorPayload(ret[4..20]);
        return socketErrorCodeToErrnoCtx(raw_code, .getpeername, sock.state);
    }
    out_addr.* = decodeIpSocketAddress(ret[4..36]);
    return .SUCCESS;
}

pub const SockOpt = enum {
    so_type,
    so_domain,
    so_protocol,
    so_acceptconn,
    so_error,
    so_reuseaddr,
    so_keepalive,
    so_rcvbuf,
    so_sndbuf,
    so_rcvtimeo_ns,
    so_sndtimeo_ns,
    tcp_nodelay,
    tcp_keepidle_ns,
    tcp_keepintvl_ns,
    tcp_keepcnt,
    ip_hop_limit,
    ipv6_v6only,
};

pub fn sockGetOptU64(fd: wasi.fd_t, opt: SockOpt, out_val: *u64) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    switch (opt) {
        .so_type => {
            out_val.* = if (sock.kind == .tcp_socket) @backingInt(wasi.filetype_t.SOCKET_STREAM) else @backingInt(wasi.filetype_t.SOCKET_DGRAM);
            return .SUCCESS;
        },
        .so_domain => {
            const fam = if (sock.kind == .tcp_socket)
                sockets_types.@"[method]tcp-socket.get-address-family"(sock.handle)
            else
                sockets_types.@"[method]udp-socket.get-address-family"(sock.handle);
            out_val.* = if (fam == 0) 1 else 2; // WASI AF_INET=1, AF_INET6=2
            return .SUCCESS;
        },
        .so_protocol => {
            out_val.* = if (sock.kind == .tcp_socket) 6 else 17; // IPPROTO_TCP=6, IPPROTO_UDP=17
            return .SUCCESS;
        },
        .so_acceptconn => {
            if (sock.kind != .tcp_socket) {
                out_val.* = 0;
                return .SUCCESS;
            }
            out_val.* = @intFromBool(sockets_types.@"[method]tcp-socket.get-is-listening"(sock.handle) != 0);
            return .SUCCESS;
        },
        .so_error => {
            if (sock.kind == .tcp_socket and sock.state == .connecting) {
                _ = finishPendingTcpConnect(sock, false);
            }
            if (sock.pending_error != 0) {
                out_val.* = sock.pending_error;
                sock.pending_error = 0;
            } else if (sock.rd_err != 0) {
                out_val.* = sock.rd_err;
                sock.rd_err = 0;
            } else if (sock.wr_err != 0) {
                out_val.* = sock.wr_err;
                sock.wr_err = 0;
            } else if (sock.pending_udp_err != 0) {
                out_val.* = sock.pending_udp_err;
                sock.pending_udp_err = 0;
            } else {
                out_val.* = 0;
            }
            return .SUCCESS;
        },
        .so_reuseaddr => {
            out_val.* = @intFromBool(sock.reuseaddr);
            return .SUCCESS;
        },
        .tcp_nodelay => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            out_val.* = @intFromBool(sock.nodelay);
            return .SUCCESS;
        },
        .so_keepalive => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            var ret: [20]u8 align(4) = @splat(0);
            sockets_types.@"[method]tcp-socket.get-keep-alive-enabled"(sock.handle, &ret);
            if (ret[0] != 0) return socketResult20ToErrno(&ret);
            out_val.* = @intFromBool(ret[4] != 0);
            return .SUCCESS;
        },
        .so_rcvbuf => {
            var ret: [24]u8 align(8) = @splat(0);
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[method]tcp-socket.get-receive-buffer-size"(sock.handle, &ret);
            } else {
                sockets_types.@"[method]udp-socket.get-receive-buffer-size"(sock.handle, &ret);
            }
            if (ret[0] != 0) return socketResult24ToErrno(&ret);
            out_val.* = std.mem.readInt(u64, ret[8..16], .little);
            return .SUCCESS;
        },
        .so_sndbuf => {
            var ret: [24]u8 align(8) = @splat(0);
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[method]tcp-socket.get-send-buffer-size"(sock.handle, &ret);
            } else {
                sockets_types.@"[method]udp-socket.get-send-buffer-size"(sock.handle, &ret);
            }
            if (ret[0] != 0) return socketResult24ToErrno(&ret);
            out_val.* = std.mem.readInt(u64, ret[8..16], .little);
            return .SUCCESS;
        },
        .so_rcvtimeo_ns => {
            out_val.* = sock.rcvtimeo_ns;
            return .SUCCESS;
        },
        .so_sndtimeo_ns => {
            out_val.* = sock.sndtimeo_ns;
            return .SUCCESS;
        },
        .tcp_keepidle_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            var ret: [24]u8 align(8) = @splat(0);
            sockets_types.@"[method]tcp-socket.get-keep-alive-idle-time"(sock.handle, &ret);
            if (ret[0] != 0) return socketResult24ToErrno(&ret);
            out_val.* = std.mem.readInt(u64, ret[8..16], .little);
            return .SUCCESS;
        },
        .tcp_keepintvl_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            var ret: [24]u8 align(8) = @splat(0);
            sockets_types.@"[method]tcp-socket.get-keep-alive-interval"(sock.handle, &ret);
            if (ret[0] != 0) return socketResult24ToErrno(&ret);
            out_val.* = std.mem.readInt(u64, ret[8..16], .little);
            return .SUCCESS;
        },
        .tcp_keepcnt => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            var ret: [20]u8 align(4) = @splat(0);
            sockets_types.@"[method]tcp-socket.get-keep-alive-count"(sock.handle, &ret);
            if (ret[0] != 0) return socketResult20ToErrno(&ret);
            out_val.* = std.mem.readInt(u32, ret[4..8], .little);
            return .SUCCESS;
        },
        .ip_hop_limit => {
            var ret: [20]u8 align(4) = @splat(0);
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[method]tcp-socket.get-hop-limit"(sock.handle, &ret);
            } else {
                sockets_types.@"[method]udp-socket.get-unicast-hop-limit"(sock.handle, &ret);
            }
            if (ret[0] != 0) return socketResult20ToErrno(&ret);
            out_val.* = ret[4];
            return .SUCCESS;
        },
        .ipv6_v6only => {
            if (sock.family != .ipv6) return .NOPROTOOPT;
            out_val.* = 1;
            return .SUCCESS;
        },
    }
}

pub fn sockSetOptU64(fd: wasi.fd_t, opt: SockOpt, val: u64) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);

    var ret: [20]u8 align(4) = @splat(0);
    switch (opt) {
        .so_type, .so_domain, .so_protocol, .so_acceptconn, .so_error => return .NOPROTOOPT,
        .so_reuseaddr => {
            sock.reuseaddr = val != 0;
            return .SUCCESS;
        },
        .tcp_nodelay => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            sock.nodelay = val != 0;
            return .SUCCESS;
        },
        .so_keepalive => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            sockets_types.@"[method]tcp-socket.set-keep-alive-enabled"(sock.handle, @intFromBool(val != 0), &ret);
            return socketResult20ToErrno(&ret);
        },
        .so_rcvbuf => {
            if (val == 0) return .INVAL;
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[method]tcp-socket.set-receive-buffer-size"(sock.handle, val, &ret);
            } else {
                sockets_types.@"[method]udp-socket.set-receive-buffer-size"(sock.handle, val, &ret);
            }
            return socketResult20ToErrno(&ret);
        },
        .so_sndbuf => {
            if (val == 0) return .INVAL;
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[method]tcp-socket.set-send-buffer-size"(sock.handle, val, &ret);
            } else {
                sockets_types.@"[method]udp-socket.set-send-buffer-size"(sock.handle, val, &ret);
            }
            return socketResult20ToErrno(&ret);
        },
        .so_rcvtimeo_ns => {
            sock.rcvtimeo_ns = val;
            return .SUCCESS;
        },
        .so_sndtimeo_ns => {
            sock.sndtimeo_ns = val;
            return .SUCCESS;
        },
        .tcp_keepidle_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            if (val == 0) return .INVAL;
            sockets_types.@"[method]tcp-socket.set-keep-alive-idle-time"(sock.handle, val, &ret);
            return socketResult20ToErrno(&ret);
        },
        .tcp_keepintvl_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            if (val == 0) return .INVAL;
            sockets_types.@"[method]tcp-socket.set-keep-alive-interval"(sock.handle, val, &ret);
            return socketResult20ToErrno(&ret);
        },
        .tcp_keepcnt => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            if (val == 0 or val > std.math.maxInt(u32)) return .INVAL;
            sockets_types.@"[method]tcp-socket.set-keep-alive-count"(sock.handle, @intCast(val), &ret);
            return socketResult20ToErrno(&ret);
        },
        .ip_hop_limit => {
            if (val == 0 or val > 255) return .INVAL;
            if (sock.kind == .tcp_socket) {
                sockets_types.@"[method]tcp-socket.set-hop-limit"(sock.handle, @intCast(val), &ret);
            } else {
                sockets_types.@"[method]udp-socket.set-unicast-hop-limit"(sock.handle, @intCast(val), &ret);
            }
            return socketResult20ToErrno(&ret);
        },
        .ipv6_v6only => {
            if (sock.family != .ipv6) return .NOPROTOOPT;
            return if (val != 0) .SUCCESS else .OPNOTSUPP;
        },
    }
}

pub fn sockGetFamily(fd: wasi.fd_t, out_family: *IpAddressFamily) wasi.errno_t {
    const acq = acquireSocket(fd);
    const sock = acq.sock orelse return acq.err;
    defer sockRelease(sock);
    out_family.* = sock.family;
    return .SUCCESS;
}

pub const PollErrorStatus = struct {
    valid: bool,
    has_err: bool,
    has_hup: bool,
};

/// Non-intrusive fd validity / error / hangup check for `poll(events == 0)` and
/// `select(errorfds)` without pulling socket imports into non-socket binaries.
pub fn fdPollErrorStatus(fd: wasi.fd_t) PollErrorStatus {
    if (isStdStream(fd)) return .{ .valid = true, .has_err = false, .has_hup = false };
    const entry = getFdEntry(fd) orelse return .{ .valid = false, .has_err = false, .has_hup = false };
    if (entry.kind == .file) return .{ .valid = true, .has_err = false, .has_hup = false };
    const sk = entry.sock orelse return .{ .valid = false, .has_err = false, .has_hup = false };
    const has_err = sk.pending_error != 0 or sk.rd_err != 0 or sk.wr_err != 0 or sk.pending_udp_err != 0;
    const has_hup = sk.state == .closed or (sk.rd_eof and sk.wr_closed) or sk.listen_eof;
    return .{ .valid = true, .has_err = has_err, .has_hup = has_hup };
}

/// Resolves `name` via `wasi:sockets/ip-name-lookup@0.3.0#resolve-addresses`, optionally
/// filtering by `family_filter` BEFORE truncating to `out_buf.len`, and stores the number
/// of written entries in `out_count`.
pub fn resolveAddressesFiltered(
    name: []const u8,
    family_filter: ?IpAddressFamily,
    out_buf: []IpAddress,
    out_count: *usize,
) LookupError {
    out_count.* = 0;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return .invalid_argument;
    var ret: [20]u8 align(4) = @splat(0);
    const callstatus = sockets_lookup.@"resolve-addresses"(name.ptr, name.len, &ret);
    if (!awaitAsyncCallInterruptible(callstatus)) return .other;
    if (ret[0] != 0) {
        const raw_code = ret[4];
        freeLookupErrorPayload(ret[4..20]);
        return lookupErrorCodeToError(raw_code);
    }
    const list_ptr_addr: usize = std.mem.readInt(u32, ret[4..8], .little);
    const list_len: usize = std.mem.readInt(u32, ret[8..12], .little);
    if (list_len == 0) return .name_unresolvable;

    const raw_bytes: [*]u8 = @ptrFromInt(list_ptr_addr);
    const elem_size: usize = 18;
    var written: usize = 0;
    for (0..list_len) |i| {
        if (written >= out_buf.len) break;
        const elem: *const [18]u8 = @ptrCast(raw_bytes + i * elem_size);
        const decoded = decodeIpAddress(elem);
        if (family_filter) |f| {
            if (decoded.family != f) continue;
        }
        out_buf[written] = decoded;
        written += 1;
    }
    freeGuestSliceAligned(raw_bytes, list_len * elem_size, .@"2");
    out_count.* = written;
    return if (written > 0) .success else .name_unresolvable;
}

/// Resolves `name` via `wasi:sockets/ip-name-lookup@0.3.0#resolve-addresses`, writing up
/// to `out_buf.len` decoded `IpAddress` entries and storing the actual count in `out_count`.
pub fn resolveAddresses(name: []const u8, out_buf: []IpAddress, out_count: *usize) LookupError {
    return resolveAddressesFiltered(name, null, out_buf, out_count);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "errorCodeToErrno 0.3.0 mapping" {
    try std.testing.expectEqual(wasi.errno_t.ACCES, errorCodeToErrno(0));
    try std.testing.expectEqual(wasi.errno_t.ALREADY, errorCodeToErrno(1));
    try std.testing.expectEqual(wasi.errno_t.BADF, errorCodeToErrno(2));
    try std.testing.expectEqual(wasi.errno_t.EXIST, errorCodeToErrno(6));
    try std.testing.expectEqual(wasi.errno_t.INVAL, errorCodeToErrno(11));
    try std.testing.expectEqual(wasi.errno_t.IO, errorCodeToErrno(12));
    try std.testing.expectEqual(wasi.errno_t.ISDIR, errorCodeToErrno(13));
    try std.testing.expectEqual(wasi.errno_t.NOENT, errorCodeToErrno(19));
    try std.testing.expectEqual(wasi.errno_t.NOTDIR, errorCodeToErrno(23));
    try std.testing.expectEqual(wasi.errno_t.NOTEMPTY, errorCodeToErrno(24));
    try std.testing.expectEqual(wasi.errno_t.OPNOTSUPP, errorCodeToErrno(26));
    try std.testing.expectEqual(wasi.errno_t.PERM, errorCodeToErrno(30));
    try std.testing.expectEqual(wasi.errno_t.PIPE, errorCodeToErrno(31));
    try std.testing.expectEqual(wasi.errno_t.ROFS, errorCodeToErrno(32));
    try std.testing.expectEqual(wasi.errno_t.SPIPE, errorCodeToErrno(33));
    try std.testing.expectEqual(wasi.errno_t.XDEV, errorCodeToErrno(35));
    try std.testing.expectEqual(wasi.errno_t.IO, errorCodeToErrno(36));
    try std.testing.expectEqual(wasi.errno_t.IO, errorCodeToErrno(99));

    try std.testing.expectEqual(wasi.errno_t.IO, cliErrorCodeToErrno(0));
    try std.testing.expectEqual(wasi.errno_t.ILSEQ, cliErrorCodeToErrno(1));
    try std.testing.expectEqual(wasi.errno_t.PIPE, cliErrorCodeToErrno(2));
}

test "descriptorTypeToFiletype 0.3.0 mapping" {
    try std.testing.expectEqual(wasi.filetype_t.BLOCK_DEVICE, descriptorTypeToFiletype(0));
    try std.testing.expectEqual(wasi.filetype_t.CHARACTER_DEVICE, descriptorTypeToFiletype(1));
    try std.testing.expectEqual(wasi.filetype_t.DIRECTORY, descriptorTypeToFiletype(2));
    try std.testing.expectEqual(wasi.filetype_t.UNKNOWN, descriptorTypeToFiletype(3));
    try std.testing.expectEqual(wasi.filetype_t.SYMBOLIC_LINK, descriptorTypeToFiletype(4));
    try std.testing.expectEqual(wasi.filetype_t.REGULAR_FILE, descriptorTypeToFiletype(5));
    try std.testing.expectEqual(wasi.filetype_t.SOCKET_STREAM, descriptorTypeToFiletype(6));
    try std.testing.expectEqual(wasi.filetype_t.UNKNOWN, descriptorTypeToFiletype(7));
}

test "writeFilestatFromDescriptorStat 0.3.0 layout" {
    var raw: [112]u8 align(8) = @splat(0);
    raw[0] = 0; // ok
    raw[8] = 5; // regular-file (0.3.0 index 5)
    std.mem.writeInt(u64, raw[24..32], 2, .little); // link-count
    std.mem.writeInt(u64, raw[32..40], 4096, .little); // size
    raw[40] = 1; // atim some
    std.mem.writeInt(i64, raw[48..56], 10, .little);
    std.mem.writeInt(u32, raw[56..60], 500, .little);
    raw[64] = 1; // mtim some
    std.mem.writeInt(i64, raw[72..80], 20, .little);
    std.mem.writeInt(u32, raw[80..84], 250, .little);
    raw[88] = 0; // ctim none

    var st: wasi.filestat_t = undefined;
    writeFilestatFromDescriptorStat(&raw, &st);
    try std.testing.expectEqual(wasi.filetype_t.REGULAR_FILE, st.filetype);
    try std.testing.expectEqual(@as(u64, 2), st.nlink);
    try std.testing.expectEqual(@as(u64, 4096), st.size);
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_s + 500), st.atim);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_s + 250), st.mtim);
    try std.testing.expectEqual(@as(u64, 0), st.ctim);
}

test "canonical ABI 0.3.0 struct layouts and spilled async parameter packing" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonString));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonStringList));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CanonEnvPair));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonEnvList));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(CanonPreopenEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonPreopenList));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(CanonDirectoryEntry));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(CanonDirectoryEntry));
    // Not on x86, where the alignment of `i64` is 4.
    if (@alignOf(i64) == 8) {
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(CanonInstant));
        try std.testing.expectEqual(@as(usize, 8), @alignOf(CanonInstant));
    }

    const open_params = packOpenAtParams(7, 1, 0x1000, 12, 0b1001, 0b0011);
    try std.testing.expectEqual(@as(i32, 7), std.mem.readInt(i32, open_params[0..4], .little));
    try std.testing.expectEqual(@as(u8, 1), open_params[4]);
    try std.testing.expectEqual(@as(u32, 0x1000), std.mem.readInt(u32, open_params[8..12], .little));
    try std.testing.expectEqual(@as(u32, 12), std.mem.readInt(u32, open_params[12..16], .little));
    try std.testing.expectEqual(@as(u8, 0b1001), open_params[16]);
    try std.testing.expectEqual(@as(u8, 0b0011), open_params[17]);

    var ok_ret: [20]u8 align(4) = @splat(0);
    try std.testing.expectEqual(wasi.errno_t.SUCCESS, descriptorResult20ToErrno(&ok_ret));

    var err_ret: [20]u8 align(4) = @splat(0);
    err_ret[0] = 1;
    err_ret[4] = 19; // no-entry at offset 4
    try std.testing.expectEqual(wasi.errno_t.NOENT, descriptorResult20ToErrno(&err_ret));

    if (builtin.os.tag == .wasip3) {
        var n: usize = 0;
        try std.testing.expectEqual(wasi.errno_t.SPIPE, fd_pread(0, undefined, 0, 0, &n));
        try std.testing.expectEqual(wasi.errno_t.SPIPE, fd_pwrite(1, undefined, 0, 0, &n));
        try std.testing.expectEqual(wasi.errno_t.SPIPE, fd_pwrite(2, undefined, 0, 0, &n));
    }
}

test "stripPreopenPrefix and resolvePathEntry" {
    try std.testing.expectEqualStrings("", stripPreopenPrefix("."));
    try std.testing.expectEqualStrings("", stripPreopenPrefix("./"));
    try std.testing.expectEqualStrings("", stripPreopenPrefix("/"));
    try std.testing.expectEqualStrings("lib", stripPreopenPrefix("/lib"));
    try std.testing.expectEqualStrings("lib", stripPreopenPrefix("/lib/"));
    try std.testing.expectEqualStrings(".ci-tmp", stripPreopenPrefix(".ci-tmp"));
    try std.testing.expectEqualStrings(".ci-tmp", stripPreopenPrefix("./.ci-tmp/"));

    const s = globalState();
    const saved_init = s.preopens_initialized;
    const saved_count = s.preopens_count;
    const saved_fd3 = s.fd_table[3];
    const saved_fd4 = s.fd_table[4];
    defer {
        s.preopens_initialized = saved_init;
        s.preopens_count = saved_count;
        s.fd_table[3] = saved_fd3;
        s.fd_table[4] = saved_fd4;
    }

    s.preopens_initialized = true;
    s.preopens_count = 2;
    s.fd_table[3] = .{
        .in_use = true,
        .is_preopen = true,
        .handle = 10,
        .preopen_name_ptr = ".",
        .preopen_name_len = 1,
    };
    s.fd_table[4] = .{
        .in_use = true,
        .is_preopen = true,
        .handle = 20,
        .preopen_name_ptr = "/lib",
        .preopen_name_len = 4,
    };

    const rel_res = resolvePathEntry(3, "foo/bar", 7).?;
    try std.testing.expectEqual(@as(i32, 10), rel_res.entry.handle);
    try std.testing.expectEqualStrings("foo/bar", rel_res.path[0..rel_res.path_len]);

    const lib_sub = resolvePathEntry(3, "/lib/std/std.zig", 16).?;
    try std.testing.expectEqual(@as(i32, 20), lib_sub.entry.handle);
    try std.testing.expectEqualStrings("std/std.zig", lib_sub.path[0..lib_sub.path_len]);

    const lib_root = resolvePathEntry(3, "/lib", 4).?;
    try std.testing.expectEqual(@as(i32, 20), lib_root.entry.handle);
    try std.testing.expectEqualStrings(".", lib_root.path[0..lib_root.path_len]);

    const unmatched = resolvePathEntry(3, "/nonexistent", 12).?;
    try std.testing.expectEqual(@as(i32, 10), unmatched.entry.handle);
    try std.testing.expectEqualStrings("/nonexistent", unmatched.path[0..unmatched.path_len]);
}

test "ShadowStackPool bounded reuse over 1,000+ acquire/release cycles without leaks" {
    const allocator = std.testing.allocator;
    var pool: ShadowStackPool = .{
        .max_cached = 4,
        .stack_size = 4096,
    };
    defer pool.deinit(allocator);

    var first_base: usize = 0;
    for (0..1024) |iter| {
        var s1 = try pool.acquire(allocator);
        try std.testing.expectEqual(@as(usize, 0), s1.stack_base & 0xf);
        try std.testing.expectEqual(@as(usize, 0), s1.stack_top & 0xf);
        try std.testing.expectEqual(s1.stack_top, s1.saved_sp);
        try std.testing.expect(s1.checkCanaryAndBounds());

        if (iter == 0) {
            first_base = s1.stack_base;
        } else {
            // Reused from bounded pool LIFO slot
            try std.testing.expectEqual(first_base, s1.stack_base);
        }

        // Simulate pushing a 32-byte frame and releasing
        s1.saved_sp -= 32;
        try std.testing.expect(s1.checkCanaryAndBounds());
        pool.release(allocator, s1);
        try std.testing.expectEqual(@as(usize, 1), pool.cached_count);
    }

    // Acquire 6 stacks concurrently (> max_cached = 4), then release all 6.
    // Only 4 should be retained in the pool; the remaining 2 must be freed immediately.
    var stacks: [6]ShadowStack = undefined;
    for (&stacks) |*s| {
        s.* = try pool.acquire(allocator);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.cached_count);
    for (stacks) |s| {
        pool.release(allocator, s);
    }
    try std.testing.expectEqual(@as(usize, 4), pool.cached_count);
}

test "TaskContext dual-stack __stack_pointer switching isolates interleaved fiber frames" {
    const allocator = std.testing.allocator;
    var pool: ShadowStackPool = .{
        .max_cached = 4,
        .stack_size = 4096,
    };
    defer pool.deinit(allocator);

    const orig_sp = getStackPointer();
    defer setStackPointer(orig_sp);

    // On non-wasm targets, initialize the simulated host SP to a sentinel value.
    if (!builtin.cpu.arch.isWasm()) {
        setStackPointer(0x7FFF_0000);
    }
    const host_sp = getStackPointer();

    var fiber_a = TaskContext.init(try pool.acquire(allocator));
    var fiber_b = TaskContext.init(try pool.acquire(allocator));
    try std.testing.expect(fiber_a.shadow_stack.stack_base != fiber_b.shadow_stack.stack_base);

    // 1. Enter Fiber A, allocate a 64-byte frame on Fiber A's shadow stack, write pattern A1
    fiber_a.enter();
    try std.testing.expectEqual(TaskContext.Status.running, fiber_a.status);
    try std.testing.expectEqual(host_sp, fiber_a.caller_sp);
    try std.testing.expectEqual(fiber_a.shadow_stack.stack_top, getStackPointer());

    const sp_a1 = getStackPointer() - 64;
    setStackPointer(sp_a1);
    const frame_a1: *[8]u64 = @ptrFromInt(sp_a1);
    for (frame_a1, 0..) |*slot, i| {
        slot.* = 0xA1A1_0000_0000_0000 | @as(u64, i);
    }

    // Suspend Fiber A back to host
    fiber_a.suspendTask();
    try std.testing.expectEqual(TaskContext.Status.suspended, fiber_a.status);
    try std.testing.expectEqual(sp_a1, fiber_a.shadow_stack.saved_sp);
    try std.testing.expectEqual(host_sp, getStackPointer());

    // 2. Enter Fiber B, allocate a 64-byte frame on Fiber B's shadow stack, write pattern B1
    fiber_b.enter();
    try std.testing.expectEqual(TaskContext.Status.running, fiber_b.status);
    try std.testing.expectEqual(host_sp, fiber_b.caller_sp);
    try std.testing.expectEqual(fiber_b.shadow_stack.stack_top, getStackPointer());

    const sp_b1 = getStackPointer() - 64;
    setStackPointer(sp_b1);
    const frame_b1: *[8]u64 = @ptrFromInt(sp_b1);
    for (frame_b1, 0..) |*slot, i| {
        slot.* = 0xB1B1_0000_0000_0000 | @as(u64, i);
    }

    // Suspend Fiber B back to host
    fiber_b.suspendTask();
    try std.testing.expectEqual(TaskContext.Status.suspended, fiber_b.status);
    try std.testing.expectEqual(sp_b1, fiber_b.shadow_stack.saved_sp);
    try std.testing.expectEqual(host_sp, getStackPointer());

    // 3. Resume Fiber A, verify frame A1 is intact, push nested frame A2, suspend again
    fiber_a.resumeTask();
    try std.testing.expectEqual(TaskContext.Status.running, fiber_a.status);
    try std.testing.expectEqual(sp_a1, getStackPointer());
    for (frame_a1, 0..) |slot, i| {
        try std.testing.expectEqual(0xA1A1_0000_0000_0000 | @as(u64, i), slot);
    }

    const sp_a2 = getStackPointer() - 32;
    setStackPointer(sp_a2);
    const frame_a2: *[4]u64 = @ptrFromInt(sp_a2);
    for (frame_a2, 0..) |*slot, i| {
        slot.* = 0xA2A2_0000_0000_0000 | @as(u64, i);
    }
    fiber_a.suspendTask();
    try std.testing.expectEqual(sp_a2, fiber_a.shadow_stack.saved_sp);
    try std.testing.expectEqual(host_sp, getStackPointer());

    // 4. Resume Fiber B, verify frame B1 is untouched by Fiber A's nested frame, then complete B
    fiber_b.resumeTask();
    try std.testing.expectEqual(sp_b1, getStackPointer());
    for (frame_b1, 0..) |slot, i| {
        try std.testing.expectEqual(0xB1B1_0000_0000_0000 | @as(u64, i), slot);
    }
    setStackPointer(fiber_b.shadow_stack.stack_top);
    fiber_b.complete(&pool, allocator);
    try std.testing.expectEqual(TaskContext.Status.completed, fiber_b.status);
    try std.testing.expectEqual(host_sp, getStackPointer());

    // 5. Resume Fiber A, verify both A2 and A1 frames are intact, pop frames and complete A
    fiber_a.resumeTask();
    try std.testing.expectEqual(sp_a2, getStackPointer());
    for (frame_a2, 0..) |slot, i| {
        try std.testing.expectEqual(0xA2A2_0000_0000_0000 | @as(u64, i), slot);
    }
    for (frame_a1, 0..) |slot, i| {
        try std.testing.expectEqual(0xA1A1_0000_0000_0000 | @as(u64, i), slot);
    }
    setStackPointer(fiber_a.shadow_stack.stack_top);
    fiber_a.complete(&pool, allocator);
    try std.testing.expectEqual(TaskContext.Status.completed, fiber_a.status);
    try std.testing.expectEqual(host_sp, getStackPointer());
}

test "ShadowStack canary and bounds verification detects corruption and overflow" {
    const allocator = std.testing.allocator;
    var pool: ShadowStackPool = .{
        .max_cached = 2,
        .stack_size = 1024,
    };
    defer pool.deinit(allocator);

    var stack = try pool.acquire(allocator);
    defer allocator.free(stack.memory);

    try std.testing.expectEqual(stack.stack_base + 16, stack.usableBase());
    try std.testing.expect(stack.checkCanaryAndBounds());
    stack.verifyCanaryAndBounds();

    // SP at exact usableBase is valid
    stack.saved_sp = stack.usableBase();
    try std.testing.expect(stack.checkCanaryAndBounds());

    // SP below usableBase (into canary region) is detected as overflow
    stack.saved_sp = stack.usableBase() - 1;
    try std.testing.expect(!stack.checkCanaryAndBounds());

    // SP above stack_top is detected as out-of-bounds
    stack.saved_sp = stack.stack_top + 16;
    try std.testing.expect(!stack.checkCanaryAndBounds());

    // Restore valid SP, then corrupt low canary word
    stack.saved_sp = stack.stack_top;
    try std.testing.expect(stack.checkCanaryAndBounds());
    stack.memory[0] ^= 0xFF;
    try std.testing.expect(!stack.checkCanaryAndBounds());

    // Restore canary and corrupt second 64-bit canary word
    stack.writeCanary();
    try std.testing.expect(stack.checkCanaryAndBounds());
    stack.memory[15] ^= 0x01;
    try std.testing.expect(!stack.checkCanaryAndBounds());

    // Re-writing canary restores validity
    stack.writeCanary();
    try std.testing.expect(stack.checkCanaryAndBounds());
}

test "TaskContext.run trampoline, status transitions, and nested active_task binding" {
    const allocator = std.testing.allocator;
    var pool: ShadowStackPool = .{
        .max_cached = 4,
        .stack_size = 4096,
    };
    defer pool.deinit(allocator);

    const orig_sp = getStackPointer();
    defer setStackPointer(orig_sp);
    const orig_active = getActiveTask();
    defer setActiveTask(orig_active);
    setActiveTask(null);

    if (!builtin.cpu.arch.isWasm()) {
        setStackPointer(0x7FFF_8000);
    }
    const host_sp = getStackPointer();

    const RunState = struct {
        pool: *ShadowStackPool,
        allocator: std.mem.Allocator,
        host_sp: usize,
        outer_sp_recorded: usize = 0,
        inner_sp_recorded: usize = 0,
        resumed_sp_recorded: usize = 0,

        fn innerBody(self: *@This(), inner_task: *TaskContext) !void {
            try std.testing.expectEqual(inner_task, getActiveTask().?);
            try std.testing.expectEqual(TaskContext.Status.running, inner_task.status);
            self.inner_sp_recorded = getStackPointer();
            try std.testing.expect(self.inner_sp_recorded >= inner_task.shadow_stack.usableBase());
            try std.testing.expect(self.inner_sp_recorded <= inner_task.shadow_stack.stack_top);
        }

        fn outerBody(self: *@This(), outer_task: *TaskContext) !u64 {
            const entry_sp = getStackPointer();
            try std.testing.expect(entry_sp >= outer_task.shadow_stack.usableBase());
            try std.testing.expect(entry_sp <= outer_task.shadow_stack.stack_top);
            try std.testing.expectEqual(outer_task, getActiveTask().?);
            try std.testing.expectEqual(TaskContext.Status.running, outer_task.status);
            try std.testing.expectEqual(@as(?*TaskContext, null), outer_task.prev_task);

            // Push a frame on the outer task's shadow stack
            const outer_frame_sp = entry_sp - 32;
            setStackPointer(outer_frame_sp);
            const slot: *u64 = @ptrFromInt(outer_frame_sp);
            slot.* = 0xCAFE_1234_5678_9ABC;
            self.outer_sp_recorded = outer_frame_sp;

            // Simulate a suspension (as waitReady / awaitAsyncCall does)
            outer_task.suspendTask();
            try std.testing.expectEqual(TaskContext.Status.suspended, outer_task.status);
            try std.testing.expectEqual(@as(?*TaskContext, null), getActiveTask());
            try std.testing.expectEqual(outer_task.caller_sp, getStackPointer());

            // While outer_task is suspended, run a nested inner task via TaskContext.run
            try TaskContext.run(self.pool, self.allocator, self, innerBody);
            try std.testing.expectEqual(@as(?*TaskContext, null), getActiveTask());
            try std.testing.expectEqual(outer_task.caller_sp, getStackPointer());

            // Resume outer_task and verify its active_task binding and shadow stack frame
            outer_task.resumeTask();
            try std.testing.expectEqual(outer_task, getActiveTask().?);
            try std.testing.expectEqual(TaskContext.Status.running, outer_task.status);
            self.resumed_sp_recorded = getStackPointer();
            try std.testing.expectEqual(outer_frame_sp, self.resumed_sp_recorded);
            const read_back = slot.*;

            // Restore SP to entry_sp so outerBody's epilogue balances to stack_top
            setStackPointer(entry_sp);
            return read_back;
        }
    };

    var state: RunState = .{
        .pool = &pool,
        .allocator = allocator,
        .host_sp = host_sp,
    };
    const result = try TaskContext.run(&pool, allocator, &state, RunState.outerBody);
    try std.testing.expectEqual(@as(u64, 0xCAFE_1234_5678_9ABC), result);
    try std.testing.expect(state.outer_sp_recorded != state.inner_sp_recorded);
    try std.testing.expectEqual(state.outer_sp_recorded, state.resumed_sp_recorded);
    try std.testing.expectEqual(@as(?*TaskContext, null), getActiveTask());
    try std.testing.expectEqual(host_sp, getStackPointer());
}

test "TaskContext waitable_set persistence and FdEntry read stream invalidation" {
    if (builtin.os.tag.isWasi()) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var pool: ShadowStackPool = .{
        .max_cached = 2,
        .stack_size = 4096,
    };
    defer pool.deinit(allocator);

    const orig_sp = getStackPointer();
    defer setStackPointer(orig_sp);
    const orig_active = getActiveTask();
    defer setActiveTask(orig_active);
    setActiveTask(null);

    if (!builtin.cpu.arch.isWasm()) {
        setStackPointer(0x7FFF_4000);
    }

    var task = TaskContext.init(try pool.acquire(allocator));
    task.enter();
    task.waitable_set = 42;
    try std.testing.expectEqual(@as(i32, 42), acquireWaitableSet());

    task.suspendTask();
    task.resumeTask();
    try std.testing.expectEqual(@as(?i32, 42), task.waitable_set);
    try std.testing.expectEqual(@as(i32, 42), acquireWaitableSet());

    task.complete(&pool, allocator);
    try std.testing.expectEqual(@as(?i32, null), task.waitable_set);

    const s = globalState();
    const saved_init = s.preopens_initialized;
    const saved_fd5 = s.fd_table[5];
    const saved_fd6 = s.fd_table[6];
    defer {
        s.preopens_initialized = saved_init;
        s.fd_table[5] = saved_fd5;
        s.fd_table[6] = saved_fd6;
    }

    s.preopens_initialized = true;
    s.fd_table[5] = .{
        .in_use = true,
        .handle = 50,
        .position = 256,
        .read_stream = 301,
        .read_fut = 302,
        .read_stream_offset = 256,
    };
    s.fd_table[6] = .{
        .in_use = true,
        .handle = 60,
        .position = 128,
        .read_stream = 401,
        .read_fut = 402,
        .read_stream_offset = 128,
    };

    invalidateReadStreamsForEntry(&s.fd_table[5]);
    try std.testing.expectEqual(@as(i32, 0), s.fd_table[5].read_stream);
    try std.testing.expectEqual(@as(i32, 0), s.fd_table[5].read_fut);
    try std.testing.expectEqual(@as(u64, 0), s.fd_table[5].read_stream_offset);
    try std.testing.expectEqual(@as(i32, 401), s.fd_table[6].read_stream);

    var newoffset: wasi.filesize_t = 0;
    try std.testing.expectEqual(wasi.errno_t.SUCCESS, fd_seek(6, 0, .CUR, &newoffset));
    try std.testing.expectEqual(@as(wasi.filesize_t, 128), newoffset);
    try std.testing.expectEqual(@as(i32, 401), s.fd_table[6].read_stream);

    try std.testing.expectEqual(wasi.errno_t.SUCCESS, fd_seek(6, 32, .CUR, &newoffset));
    try std.testing.expectEqual(@as(wasi.filesize_t, 160), newoffset);
    try std.testing.expectEqual(@as(i32, 0), s.fd_table[6].read_stream);
}

test "CoopStartArgs layout and cooperative futex waitlist FIFO dequeue" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(CoopStartArgs, "stack_top"));

    var val_a: u32 = 1;
    var val_b: u32 = 2;

    const bucket = &globalState().futex_buckets[futexBucketIndex(@intFromPtr(&val_a))];
    const saved_head = bucket.*;
    defer bucket.* = saved_head;
    bucket.* = null;

    var n1: WaitNode = .{ .kind = 0, .tid_or_future = 10, .addr = @intFromPtr(&val_a) };
    var n_other: WaitNode = .{ .kind = 0, .tid_or_future = 11, .addr = @intFromPtr(&val_b) };
    var n2: WaitNode = .{ .kind = 0, .tid_or_future = 12, .addr = @intFromPtr(&val_a) };
    waitlistPushBack(bucket, &n1);
    waitlistPushBack(bucket, &n_other);
    waitlistPushBack(bucket, &n2);

    // Waking 1 waiter on val_a must wake n1 (FIFO), leaving n_other and n2 queued.
    // Guarded to non-wasip3 so single-threaded `p3.zig` unit tests emit zero `🧵`
    // imports and never pass synthetic thread IDs to `thread.resume-later`.
    if (builtin.os.tag != .wasip3) {
        try std.testing.expectEqual(FutexWaitResult.again, futexWait(&val_a, 99));
        try std.testing.expectEqual(@as(u32, 1), futexWake(&val_a, 1, false));
        try std.testing.expect(n1.woken);
        try std.testing.expect(!n_other.woken);
        try std.testing.expect(!n2.woken);
        try std.testing.expectEqual(@as(u32, 1), futexWake(&val_a, 4, false));
        try std.testing.expect(n2.woken);
        try std.testing.expect(!n_other.woken);
        try std.testing.expectEqual(@as(?*WaitNode, &n_other), bucket.*);
    }
}

test "wasi:sockets@0.3.0 Canonical ABI packing, decoding, and error mapping" {
    try std.testing.expectEqual(wasi.errno_t.ACCES, socketErrorCodeToErrno(0));
    try std.testing.expectEqual(wasi.errno_t.OPNOTSUPP, socketErrorCodeToErrno(1));
    try std.testing.expectEqual(wasi.errno_t.INVAL, socketErrorCodeToErrno(2));
    try std.testing.expectEqual(wasi.errno_t.NOMEM, socketErrorCodeToErrno(3));
    try std.testing.expectEqual(wasi.errno_t.TIMEDOUT, socketErrorCodeToErrno(4));
    try std.testing.expectEqual(wasi.errno_t.ADDRNOTAVAIL, socketErrorCodeToErrno(6));
    try std.testing.expectEqual(wasi.errno_t.ADDRINUSE, socketErrorCodeToErrno(7));
    try std.testing.expectEqual(wasi.errno_t.HOSTUNREACH, socketErrorCodeToErrno(8));
    try std.testing.expectEqual(wasi.errno_t.CONNREFUSED, socketErrorCodeToErrno(9));
    try std.testing.expectEqual(wasi.errno_t.PIPE, socketErrorCodeToErrno(10));
    try std.testing.expectEqual(wasi.errno_t.CONNRESET, socketErrorCodeToErrno(11));
    try std.testing.expectEqual(wasi.errno_t.CONNABORTED, socketErrorCodeToErrno(12));
    try std.testing.expectEqual(wasi.errno_t.MSGSIZE, socketErrorCodeToErrno(13));
    try std.testing.expectEqual(wasi.errno_t.IO, socketErrorCodeToErrno(14));

    try std.testing.expectEqual(wasi.errno_t.ISCONN, socketErrorCodeToErrnoCtx(5, .connect, .connected));
    try std.testing.expectEqual(wasi.errno_t.ALREADY, socketErrorCodeToErrnoCtx(5, .connect, .connecting));
    try std.testing.expectEqual(wasi.errno_t.NOTCONN, socketErrorCodeToErrnoCtx(5, .io, .unbound));
    try std.testing.expectEqual(wasi.errno_t.NOTCONN, socketErrorCodeToErrnoCtx(5, .getpeername, .bound));

    try std.testing.expectEqual(LookupError.access_denied, lookupErrorCodeToError(0));
    try std.testing.expectEqual(LookupError.invalid_argument, lookupErrorCodeToError(1));
    try std.testing.expectEqual(LookupError.name_unresolvable, lookupErrorCodeToError(2));
    try std.testing.expectEqual(LookupError.temporary_resolver_failure, lookupErrorCodeToError(3));
    try std.testing.expectEqual(LookupError.permanent_resolver_failure, lookupErrorCodeToError(4));
    try std.testing.expectEqual(LookupError.other, lookupErrorCodeToError(5));

    // IPv4 socket address round-trip
    var v4: IpSocketAddress = .{ .family = .ipv4, .port = 8080 };
    v4.bytes[0] = 127;
    v4.bytes[1] = 0;
    v4.bytes[2] = 0;
    v4.bytes[3] = 1;
    const enc4 = encodeIpSocketAddress(v4);
    try std.testing.expectEqual(@as(u8, 0), enc4[0]);
    try std.testing.expectEqual(@as(u16, 8080), std.mem.readInt(u16, enc4[4..6], .little));
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, enc4[6..10]);
    const dec4 = decodeIpSocketAddress(&enc4);
    try std.testing.expectEqual(IpAddressFamily.ipv4, dec4.family);
    try std.testing.expectEqual(@as(u16, 8080), dec4.port);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, dec4.bytes[0..4]);

    // IPv6 socket address round-trip (2001:db8::1 port 443, flow 0x1234, scope 7)
    var v6: IpSocketAddress = .{
        .family = .ipv6,
        .port = 443,
        .bytes = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        .flow_info = 0x1234,
        .scope_id = 7,
    };
    const enc6 = encodeIpSocketAddress(v6);
    try std.testing.expectEqual(@as(u8, 1), enc6[0]);
    try std.testing.expectEqual(@as(u16, 443), std.mem.readInt(u16, enc6[4..6], .little));
    try std.testing.expectEqual(@as(u32, 0x1234), std.mem.readInt(u32, enc6[8..12], .little));
    try std.testing.expectEqual(@as(u16, 0x2001), std.mem.readInt(u16, enc6[12..14], .little));
    try std.testing.expectEqual(@as(u16, 0x0db8), std.mem.readInt(u16, enc6[14..16], .little));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, enc6[26..28], .little));
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, enc6[28..32], .little));
    const dec6 = decodeIpSocketAddress(&enc6);
    try std.testing.expectEqual(IpAddressFamily.ipv6, dec6.family);
    try std.testing.expectEqual(@as(u16, 443), dec6.port);
    try std.testing.expectEqual(@as(u32, 0x1234), dec6.flow_info);
    try std.testing.expectEqual(@as(u32, 7), dec6.scope_id);
    try std.testing.expectEqualSlices(u8, &v6.bytes, &dec6.bytes);

    // ip-address (18 bytes) decoding for IPv4 and IPv6
    var raw_ip4: [18]u8 = @splat(0);
    raw_ip4[0] = 0;
    raw_ip4[2] = 10;
    raw_ip4[3] = 20;
    raw_ip4[4] = 30;
    raw_ip4[5] = 40;
    const ip4 = decodeIpAddress(&raw_ip4);
    try std.testing.expectEqual(IpAddressFamily.ipv4, ip4.family);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, ip4.bytes[0..4]);

    var raw_ip6: [18]u8 = @splat(0);
    raw_ip6[0] = 1;
    std.mem.writeInt(u16, raw_ip6[2..4], 0xfe80, .little);
    std.mem.writeInt(u16, raw_ip6[16..18], 1, .little);
    const ip6 = decodeIpAddress(&raw_ip6);
    try std.testing.expectEqual(IpAddressFamily.ipv6, ip6.family);
    try std.testing.expectEqual(@as(u8, 0xfe), ip6.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x80), ip6.bytes[1]);
    try std.testing.expectEqual(@as(u8, 0x00), ip6.bytes[14]);
    try std.testing.expectEqual(@as(u8, 0x01), ip6.bytes[15]);

    // Spilled async parameter packing
    const tcp_conn = packTcpConnectParams(9, v4);
    try std.testing.expectEqual(@as(i32, 9), std.mem.readInt(i32, tcp_conn[0..4], .little));
    try std.testing.expectEqual(@as(u16, 8080), std.mem.readInt(u16, tcp_conn[8..10], .little));

    const udp_send_some = packUdpSendParams(11, 0x2000, 128, v4);
    try std.testing.expectEqual(@as(i32, 11), std.mem.readInt(i32, udp_send_some[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x2000), std.mem.readInt(u32, udp_send_some[4..8], .little));
    try std.testing.expectEqual(@as(u32, 128), std.mem.readInt(u32, udp_send_some[8..12], .little));
    try std.testing.expectEqual(@as(u8, 1), udp_send_some[12]);
    try std.testing.expectEqual(@as(u16, 8080), std.mem.readInt(u16, udp_send_some[20..22], .little));

    const udp_send_none = packUdpSendParams(11, 0x2000, 128, null);
    try std.testing.expectEqual(@as(u8, 0), udp_send_none[12]);

    // 24-byte result<u64, error-code> error offset at byte 8
    var r24: [24]u8 align(8) = @splat(0);
    r24[0] = 1;
    r24[8] = 9; // connection-refused
    try std.testing.expectEqual(wasi.errno_t.CONNREFUSED, socketResult24ToErrno(&r24));
}
