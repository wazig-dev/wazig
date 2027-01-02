//! WASI Preview 2 (0.2.6) Canonical ABI imports and Preview 1 compatibility wrappers.

const builtin = @import("builtin");
const std = @import("std");
const wasi = std.os.wasi;

// ============================================================================
// Canonical ABI 0.2.6 Extern Declarations
// ============================================================================

// wasi:cli/exit@0.2.6
pub extern "wasi:cli/exit@0.2.6" fn exit(status: i32) noreturn;

// wasi:cli/stdin@0.2.6, wasi:cli/stdout@0.2.6, wasi:cli/stderr@0.2.6
pub extern "wasi:cli/stdin@0.2.6" fn @"get-stdin"() i32;
pub extern "wasi:cli/stdout@0.2.6" fn @"get-stdout"() i32;
pub extern "wasi:cli/stderr@0.2.6" fn @"get-stderr"() i32;

// wasi:cli/terminal-*@0.2.6
pub const terminal = struct {
    pub extern "wasi:cli/terminal-stdin@0.2.6" fn @"get-terminal-stdin"(ret_area: *[2]i32) void;
    pub extern "wasi:cli/terminal-stdout@0.2.6" fn @"get-terminal-stdout"(ret_area: *[2]i32) void;
    pub extern "wasi:cli/terminal-stderr@0.2.6" fn @"get-terminal-stderr"(ret_area: *[2]i32) void;
    pub extern "wasi:cli/terminal-input@0.2.6" fn @"[resource-drop]terminal-input"(handle: i32) void;
    pub extern "wasi:cli/terminal-output@0.2.6" fn @"[resource-drop]terminal-output"(handle: i32) void;
};

// wasi:cli/environment@0.2.6
pub extern "wasi:cli/environment@0.2.6" fn @"get-arguments"(ret_area: *anyopaque) void;
pub extern "wasi:cli/environment@0.2.6" fn @"get-environment"(ret_area: *anyopaque) void;
pub extern "wasi:cli/environment@0.2.6" fn @"initial-cwd"(ret_area: *anyopaque) void;

// wasi:io/error@0.2.6
pub extern "wasi:io/error@0.2.6" fn @"[resource-drop]error"(handle: i32) void;

// wasi:io/poll@0.2.6
pub extern "wasi:io/poll@0.2.6" fn @"[method]pollable.ready"(self: i32) i32;
pub extern "wasi:io/poll@0.2.6" fn @"[method]pollable.block"(self: i32) void;
pub extern "wasi:io/poll@0.2.6" fn poll(in_ptr: [*]const i32, in_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:io/poll@0.2.6" fn @"[resource-drop]pollable"(handle: i32) void;

// wasi:io/streams@0.2.6
pub extern "wasi:io/streams@0.2.6" fn @"[method]input-stream.read"(self: i32, len: u64, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]input-stream.blocking-read"(self: i32, len: u64, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]input-stream.subscribe"(self: i32) i32;
pub extern "wasi:io/streams@0.2.6" fn @"[resource-drop]input-stream"(handle: i32) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]output-stream.check-write"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]output-stream.write"(self: i32, ptr: [*]const u8, len: usize, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]output-stream.blocking-write-and-flush"(self: i32, ptr: [*]const u8, len: usize, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]output-stream.flush"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]output-stream.blocking-flush"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:io/streams@0.2.6" fn @"[method]output-stream.subscribe"(self: i32) i32;
pub extern "wasi:io/streams@0.2.6" fn @"[resource-drop]output-stream"(handle: i32) void;

// wasi:sockets@0.2.6
pub extern "wasi:sockets/instance-network@0.2.6" fn @"instance-network"() i32;
pub extern "wasi:sockets/network@0.2.6" fn @"[resource-drop]network"(handle: i32) void;

pub const tcp = struct {
    pub extern "wasi:sockets/tcp-create-socket@0.2.6" fn @"create-tcp-socket"(family: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.start-bind"(
        self: i32,
        network: i32,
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
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.finish-bind"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.start-connect"(
        self: i32,
        network: i32,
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
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.finish-connect"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.start-listen"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.finish-listen"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.accept"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.local-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.remote-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.is-listening"(self: i32) i32;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.address-family"(self: i32) i32;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-listen-backlog-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.keep-alive-enabled"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-keep-alive-enabled"(self: i32, value: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.keep-alive-idle-time"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-keep-alive-idle-time"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.keep-alive-interval"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-keep-alive-interval"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.keep-alive-count"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-keep-alive-count"(self: i32, value: u32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.hop-limit"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-hop-limit"(self: i32, value: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.receive-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-receive-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.send-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.set-send-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.subscribe"(self: i32) i32;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[method]tcp-socket.shutdown"(self: i32, how: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/tcp@0.2.6" fn @"[resource-drop]tcp-socket"(handle: i32) void;
};

pub const udp = struct {
    pub extern "wasi:sockets/udp-create-socket@0.2.6" fn @"create-udp-socket"(family: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.start-bind"(
        self: i32,
        network: i32,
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
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.finish-bind"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.stream"(
        self: i32,
        some: i32,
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
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.local-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.remote-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.address-family"(self: i32) i32;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.unicast-hop-limit"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.set-unicast-hop-limit"(self: i32, value: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.receive-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.set-receive-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.send-buffer-size"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.set-send-buffer-size"(self: i32, value: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]udp-socket.subscribe"(self: i32) i32;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]incoming-datagram-stream.receive"(self: i32, max_results: u64, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]incoming-datagram-stream.subscribe"(self: i32) i32;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]outgoing-datagram-stream.check-send"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]outgoing-datagram-stream.send"(self: i32, datagrams: *const anyopaque, len: usize, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[method]outgoing-datagram-stream.subscribe"(self: i32) i32;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[resource-drop]udp-socket"(handle: i32) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[resource-drop]incoming-datagram-stream"(handle: i32) void;
    pub extern "wasi:sockets/udp@0.2.6" fn @"[resource-drop]outgoing-datagram-stream"(handle: i32) void;
};

pub const ip_name_lookup = struct {
    pub extern "wasi:sockets/ip-name-lookup@0.2.6" fn @"resolve-addresses"(network: i32, name: [*]const u8, name_len: usize, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/ip-name-lookup@0.2.6" fn @"[method]resolve-address-stream.resolve-next-address"(self: i32, ret_area: *anyopaque) void;
    pub extern "wasi:sockets/ip-name-lookup@0.2.6" fn @"[method]resolve-address-stream.subscribe"(self: i32) i32;
    pub extern "wasi:sockets/ip-name-lookup@0.2.6" fn @"[resource-drop]resolve-address-stream"(handle: i32) void;
};

// wasi:clocks/monotonic-clock@0.2.6
pub const monotonic_clock = struct {
    pub extern "wasi:clocks/monotonic-clock@0.2.6" fn now() u64;
    pub extern "wasi:clocks/monotonic-clock@0.2.6" fn resolution() u64;
    pub extern "wasi:clocks/monotonic-clock@0.2.6" fn @"subscribe-instant"(when: u64) i32;
    pub extern "wasi:clocks/monotonic-clock@0.2.6" fn @"subscribe-duration"(when: u64) i32;
};
pub const @"subscribe-instant" = monotonic_clock.@"subscribe-instant";
pub const @"subscribe-duration" = monotonic_clock.@"subscribe-duration";

// wasi:clocks/wall-clock@0.2.6
pub const wall_clock = struct {
    pub extern "wasi:clocks/wall-clock@0.2.6" fn now(ret_area: *anyopaque) void;
    pub extern "wasi:clocks/wall-clock@0.2.6" fn resolution(ret_area: *anyopaque) void;
};

// wasi:random/random@0.2.6
pub extern "wasi:random/random@0.2.6" fn @"get-random-bytes"(len: u64, ret_area: *anyopaque) void;
pub extern "wasi:random/random@0.2.6" fn @"get-random-u64"() u64;

// wasi:filesystem/preopens@0.2.6
pub extern "wasi:filesystem/preopens@0.2.6" fn @"get-directories"(ret_area: *anyopaque) void;

// wasi:filesystem/types@0.2.6
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.read-via-stream"(self: i32, offset: u64, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.write-via-stream"(self: i32, offset: u64, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.append-via-stream"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.advise"(self: i32, offset: u64, length: u64, advice: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.sync-data"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.get-flags"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.get-type"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.set-size"(self: i32, size: u64, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.set-times"(
    self: i32,
    atim_tag: i32,
    atim_sec: u64,
    atim_nsec: u32,
    mtim_tag: i32,
    mtim_sec: u64,
    mtim_nsec: u32,
    ret_area: *anyopaque,
) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.read"(self: i32, length: u64, offset: u64, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.write"(self: i32, buf_ptr: [*]const u8, buf_len: usize, offset: u64, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.read-directory"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.sync"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.create-directory-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.stat"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.stat-at"(self: i32, path_flags: u32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.set-times-at"(
    self: i32,
    path_flags: u32,
    path_ptr: [*]const u8,
    path_len: usize,
    atim_tag: i32,
    atim_sec: u64,
    atim_nsec: u32,
    mtim_tag: i32,
    mtim_sec: u64,
    mtim_nsec: u32,
    ret_area: *anyopaque,
) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.link-at"(
    self: i32,
    old_path_flags: u32,
    old_path_ptr: [*]const u8,
    old_path_len: usize,
    new_descriptor: i32,
    new_path_ptr: [*]const u8,
    new_path_len: usize,
    ret_area: *anyopaque,
) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.open-at"(
    self: i32,
    path_flags: u32,
    path_ptr: [*]const u8,
    path_len: usize,
    open_flags: u32,
    flags: u32,
    ret_area: *anyopaque,
) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.readlink-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.remove-directory-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.rename-at"(
    self: i32,
    old_path_ptr: [*]const u8,
    old_path_len: usize,
    new_descriptor: i32,
    new_path_ptr: [*]const u8,
    new_path_len: usize,
    ret_area: *anyopaque,
) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.symlink-at"(
    self: i32,
    old_path_ptr: [*]const u8,
    old_path_len: usize,
    new_path_ptr: [*]const u8,
    new_path_len: usize,
    ret_area: *anyopaque,
) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.unlink-file-at"(self: i32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.is-same-object"(self: i32, other: i32) i32;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.metadata-hash"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]descriptor.metadata-hash-at"(self: i32, path_flags: u32, path_ptr: [*]const u8, path_len: usize, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[method]directory-entry-stream.read-directory-entry"(self: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"filesystem-error-code"(err: i32, ret_area: *anyopaque) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[resource-drop]descriptor"(handle: i32) void;
pub extern "wasi:filesystem/types@0.2.6" fn @"[resource-drop]directory-entry-stream"(handle: i32) void;

// ============================================================================
// Canonical ABI Return Area Structures & Helpers
// ============================================================================

pub const CanonString = extern struct {
    ptr: [*]u8,
    len: usize,
};

pub const CanonStringList = extern struct {
    ptr: [*]const CanonString,
    len: usize,
};

pub const CanonEnvPair = extern struct {
    k_ptr: [*]u8,
    k_len: usize,
    v_ptr: [*]u8,
    v_len: usize,
};

pub const CanonEnvList = extern struct {
    ptr: [*]const CanonEnvPair,
    len: usize,
};

pub const CanonPreopenEntry = extern struct {
    handle: i32,
    name_ptr: [*]const u8,
    name_len: usize,
};

pub const CanonPreopenList = extern struct {
    ptr: [*]const CanonPreopenEntry,
    len: usize,
};

pub const CanonDatetime = extern struct {
    seconds: u64,
    nanoseconds: u32,
    _pad: u32 = 0,
};

pub fn errorCodeToErrno(code: u32) wasi.errno_t {
    return switch (code) {
        0 => .ACCES, // access
        1 => .AGAIN, // would-block
        2 => .ALREADY, // already
        3 => .BADF, // bad-descriptor
        4 => .BUSY, // busy
        5 => .DEADLK, // deadlock
        6 => .DQUOT, // quota
        7 => .EXIST, // exist
        8 => .FBIG, // file-too-large
        9 => .ILSEQ, // illegal-byte-sequence
        10 => .INPROGRESS, // in-progress
        11 => .INTR, // interrupted
        12 => .INVAL, // invalid
        13 => .IO, // io
        14 => .ISDIR, // is-directory
        15 => .LOOP, // loop
        16 => .MLINK, // too-many-links
        17 => .MSGSIZE, // message-size
        18 => .NAMETOOLONG, // name-too-long
        19 => .NODEV, // no-device
        20 => .NOENT, // no-entry
        21 => .NOLCK, // no-lock
        22 => .NOMEM, // insufficient-memory
        23 => .NOSPC, // insufficient-space
        24 => .NOTDIR, // not-directory
        25 => .NOTEMPTY, // not-empty
        26 => .NOTRECOVERABLE, // not-recoverable
        27 => .OPNOTSUPP, // unsupported
        28 => .NOTTY, // no-tty
        29 => .NXIO, // no-such-device
        30 => .OVERFLOW, // overflow
        31 => .PERM, // not-permitted
        32 => .PIPE, // pipe
        33 => .ROFS, // read-only
        34 => .SPIPE, // invalid-seek
        35 => .TXTBSY, // text-file-busy
        36 => .XDEV, // cross-device
        else => .IO,
    };
}

pub fn descriptorTypeToFiletype(dtype: u8) wasi.filetype_t {
    return switch (dtype) {
        0 => .UNKNOWN, // unknown
        1 => .BLOCK_DEVICE, // block-device
        2 => .CHARACTER_DEVICE, // character-device
        3 => .DIRECTORY, // directory
        4 => .UNKNOWN, // fifo
        5 => .SYMBOLIC_LINK, // symbolic-link
        6 => .REGULAR_FILE, // regular-file
        7 => .SOCKET_STREAM, // socket
        else => .UNKNOWN,
    };
}

fn descriptorErrorOnlyResult(ret: *const [8]u8) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    const code: u32 = if (ret[1] != 0) ret[1] else std.mem.readInt(u32, ret[4..8], .little);
    return errorCodeToErrno(code);
}

fn optionDatetimeToTimestamp(opt: *const [24]u8) wasi.timestamp_t {
    if (opt[0] == 0) return 0;
    const sec = std.mem.readInt(u64, opt[8..16], .little);
    const nsec = std.mem.readInt(u32, opt[16..20], .little);
    return sec *| std.time.ns_per_s +| nsec;
}

pub fn writeFilestatFromDescriptorStat(ret: *const [104]u8, buf: *wasi.filestat_t) void {
    buf.* = .{
        .dev = 0,
        .ino = 0,
        .filetype = descriptorTypeToFiletype(ret[8]),
        .nlink = std.mem.readInt(u64, ret[16..24], .little),
        .size = std.mem.readInt(u64, ret[24..32], .little),
        .atim = optionDatetimeToTimestamp(ret[32..56]),
        .mtim = optionDatetimeToTimestamp(ret[56..80]),
        .ctim = optionDatetimeToTimestamp(ret[80..104]),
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

const NewTimestamp = struct {
    tag: i32,
    sec: u64,
    nsec: u32,
};

fn decodeFstTimestamps(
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
        .sec = st_atim / std.time.ns_per_s,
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
        .sec = st_mtim / std.time.ns_per_s,
        .nsec = @intCast(st_mtim % std.time.ns_per_s),
    } else .{
        .tag = 0,
        .sec = 0,
        .nsec = 0,
    };

    return .{ .atim = atim, .mtim = mtim };
}

fn freeGuestSlice(ptr: [*]u8, len: usize) void {
    if (len == 0) return;
    // With libc, `cabi_realloc` allocates from the libc heap.
    if (builtin.link_libc) {
        std.c.free(ptr);
    } else {
        std.heap.wasm_allocator.free(ptr[0..len]);
    }
}

// ============================================================================
// WASI Sockets 0.2.6 State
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
    bytes: [16]u8 = @splat(0),
};

pub const IpSocketAddress = extern struct {
    family: IpAddressFamily = .ipv4,
    _pad: u8 = 0,
    port: u16 = 0,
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

const SocketStateEnum = enum {
    unbound,
    bound,
    connecting,
    connected,
    listening,
    closed,
};

const SocketState = struct {
    kind: FdKind,
    family: IpAddressFamily,
    handle: i32,
    state: SocketStateEnum = .unbound,
    nonblocking: bool = false,
    input: i32 = -1,
    output: i32 = -1,
    udp_in: i32 = -1,
    udp_out: i32 = -1,
    udp_remote: ?IpSocketAddress = null,
    udp_peek_data: ?[]u8 = null,
    udp_peek_addr: ?IpSocketAddress = null,
    peek_data: ?[]u8 = null,
    peek_offset: usize = 0,
    rd_eof: bool = false,
    wr_closed: bool = false,
    /// A failed connection, or an error of a UDP socket. `SO_ERROR` or the next call reports it.
    pending_error: wasi.errno_t = .SUCCESS,
    /// The error that ends a TCP connection, reported by `recv` after the data in `peek_data`.
    recv_error: wasi.errno_t = .SUCCESS,
    /// An error after `send` had already accepted the data, reported by the next `send`.
    send_error: wasi.errno_t = .SUCCESS,
    /// Whether the connection broke while sending. The end of the input is not the end of the data
    /// then, and `recv` says so, unless `send` has already reported it.
    broken: enum { no, yes, reported } = .no,
    rcvtimeo_ns: u64 = 0,
    sndtimeo_ns: u64 = 0,
    reuseaddr: bool = false,
    nodelay: bool = false,
};

/// With libc, files belong to the Preview 1 adapter. It uses the lowest free descriptor, after the
/// standard streams and the preopened directories. Many programs do not accept descriptors from 1024
/// (`FD_SETSIZE`) on for `select`, so sockets start well below that. If there are so many files that
/// both would get the same descriptor, `allocSocketFd` and `SocketOps.renumber_file` avoid that.
///
/// Standard streams can be closed. Then a file or a socket gets their descriptor first.
pub const first_socket_fd: wasi.fd_t = 512;
const socket_fd_base = first_socket_fd;
const max_socket_descriptors = 4096;
const SocketGlobalState = struct {
    /// The first slots are for the descriptors of the standard streams, the next one is for `first_socket_fd`.
    socket_slots: ?[*]?*SocketState = null,
    network_handle: i32 = -1,
};
var socket_state: SocketGlobalState = .{};

pub const SocketOps = extern struct {
    is_socket: *const fn (wasi.fd_t) callconv(.c) bool,
    close: *const fn (wasi.fd_t) callconv(.c) wasi.errno_t,
    read: *const fn (wasi.fd_t, [*]const wasi.iovec_t, usize, *usize) callconv(.c) wasi.errno_t,
    write: *const fn (wasi.fd_t, [*]const wasi.ciovec_t, usize, *usize) callconv(.c) wasi.errno_t,
    fdstat_get: *const fn (wasi.fd_t, *wasi.fdstat_t) callconv(.c) wasi.errno_t,
    fdstat_set_flags: *const fn (wasi.fd_t, wasi.fdflags_t) callconv(.c) wasi.errno_t,
    filestat_get: *const fn (wasi.fd_t, *wasi.filestat_t) callconv(.c) wasi.errno_t,
    poll: *const fn (wasi.fd_t, i16) callconv(.c) i16,
    pollable: *const fn (wasi.fd_t, i16) callconv(.c) i32,
    ioctl: *const fn (wasi.fd_t, c_int, *c_int) callconv(.c) c_int,
    renumber: *const fn (wasi.fd_t, wasi.fd_t) callconv(.c) wasi.errno_t,
    /// Gives a file that was just opened another descriptor, because a socket has the same one.
    renumber_file: *const fn (*wasi.fd_t) callconv(.c) wasi.errno_t,
};

pub const SocketPollFd = extern struct {
    fd: c_int,
    events: i16,
    revents: i16,
};

fn socketState() *SocketGlobalState {
    return &socket_state;
}

fn socketErrorToErrno(code: u8) wasi.errno_t {
    return switch (code) {
        0 => .IO,
        1 => .ACCES,
        2 => .OPNOTSUPP,
        3 => .INVAL,
        4 => .NOMEM,
        5 => .TIMEDOUT,
        6 => .ALREADY,
        7 => .INVAL,
        8 => .AGAIN,
        9 => .INVAL,
        10 => .MFILE,
        11 => .ADDRNOTAVAIL,
        12 => .ADDRINUSE,
        13 => .HOSTUNREACH,
        14 => .CONNREFUSED,
        15 => .CONNRESET,
        16 => .CONNABORTED,
        17 => .MSGSIZE,
        18 => .NOENT,
        19 => .AGAIN,
        20 => .IO,
        else => .IO,
    };
}

fn socketResult2(ret: *const [2]u8) wasi.errno_t {
    return if (ret[0] == 0) .SUCCESS else socketErrorToErrno(ret[1]);
}

fn socketResult8(ret: *const [8]u8, out: *i32) wasi.errno_t {
    if (ret[0] != 0) return socketErrorToErrno(ret[4]);
    out.* = std.mem.readInt(i32, ret[4..8], .little);
    return .SUCCESS;
}

/// The function that gives the exact code, `network-error-code`, is unstable: a program that
/// imports it only starts if the runtime turns it on.
fn streamErrorToErrno(handle: i32, assumed: wasi.errno_t) wasi.errno_t {
    @"[resource-drop]error"(handle);
    return assumed;
}

fn streamResultToErrno(ret: *const [12]u8) wasi.errno_t {
    if (ret[0] == 0) return .SUCCESS;
    return if (ret[4] == 1) .PIPE else streamErrorToErrno(std.mem.readInt(i32, ret[8..12], .little), .PIPE);
}

fn ensureNetwork() i32 {
    const state = socketState();
    if (state.network_handle < 0) state.network_handle = @"instance-network"();
    return state.network_handle;
}

fn allocSocketFd(sock: *SocketState) ?wasi.fd_t {
    const state = socketState();
    if (state.socket_slots == null) {
        const slots = std.heap.wasm_allocator.alloc(?*SocketState, max_socket_descriptors) catch return null;
        @memset(slots, null);
        state.socket_slots = slots.ptr;
    }
    for (state.socket_slots.?[0..max_socket_descriptors], 0..) |*slot, i| {
        const fd: wasi.fd_t = @intCast(if (i < closed_streams.len) i else i - closed_streams.len + socket_fd_base);
        if (slot.* != null or isAdapterFd(fd)) continue;
        // With libc, only the adapter knew this.
        if (i < closed_streams.len) closed_streams[i] = true;
        slot.* = sock;
        return fd;
    }
    return null;
}

/// Whether a standard stream, a file or a directory has this descriptor. With libc, the Preview 1 adapter has them.
pub fn isAdapterFd(fd: wasi.fd_t) bool {
    return wasi.fd_renumber(fd, fd) == .SUCCESS;
}

fn socketSlot(fd: wasi.fd_t) ?*?*SocketState {
    const slots = socketState().socket_slots orelse return null;
    if (fd < 0) return null;
    var idx: usize = @intCast(fd);
    if (idx >= closed_streams.len) {
        if (fd < socket_fd_base) return null;
        idx = idx - socket_fd_base + closed_streams.len;
    }
    return if (idx < max_socket_descriptors) &slots[idx] else null;
}

fn getSocket(fd: wasi.fd_t) ?*SocketState {
    const slot = socketSlot(fd) orelse return null;
    return slot.*;
}

/// The error of a socket function for a descriptor that `getSocket` does not know. With libc, the callers check
/// whether it is a file, because the Preview 1 adapter has the files then.
fn notSocketErrno(fd: wasi.fd_t) wasi.errno_t {
    if (builtin.link_libc) return .BADF;
    return if (isStdStream(fd) or getFdEntry(fd) != null) .NOTSOCK else .BADF;
}

fn removeSocket(fd: wasi.fd_t) ?*SocketState {
    const slot = socketSlot(fd) orelse return null;
    const sock = slot.*;
    slot.* = null;
    return sock;
}

fn dropSocket(sock: *SocketState) void {
    if (sock.peek_data) |data| std.heap.wasm_allocator.free(data);
    if (sock.udp_peek_data) |data| std.heap.wasm_allocator.free(data);
    if (sock.input >= 0) @"[resource-drop]input-stream"(sock.input);
    if (sock.output >= 0) @"[resource-drop]output-stream"(sock.output);
    if (sock.udp_in >= 0) udp.@"[resource-drop]incoming-datagram-stream"(sock.udp_in);
    if (sock.udp_out >= 0) udp.@"[resource-drop]outgoing-datagram-stream"(sock.udp_out);
    if (sock.kind == .tcp_socket)
        tcp.@"[resource-drop]tcp-socket"(sock.handle)
    else
        udp.@"[resource-drop]udp-socket"(sock.handle);
    std.heap.wasm_allocator.destroy(sock);
}

fn flatAddress(addr: IpSocketAddress) [12]i32 {
    var flat: [12]i32 = @splat(0);
    flat[0] = @backingInt(addr.family);
    flat[1] = addr.port;
    if (addr.family == .ipv4) {
        flat[2] = addr.bytes[0];
        flat[3] = addr.bytes[1];
        flat[4] = addr.bytes[2];
        flat[5] = addr.bytes[3];
    } else {
        flat[2] = @bitCast(addr.flow_info);
        for (0..8) |i| {
            flat[3 + i] = std.mem.readInt(u16, addr.bytes[i * 2 ..][0..2], .big);
        }
        flat[11] = @bitCast(addr.scope_id);
    }
    return flat;
}

fn decodeSocketAddress(raw: *const [36]u8) IpSocketAddress {
    const family: IpAddressFamily = if (raw[4] == 0) .ipv4 else .ipv6;
    var addr: IpSocketAddress = .{
        .family = family,
        .port = std.mem.readInt(u16, raw[8..10], .little),
    };
    if (family == .ipv4) {
        @memcpy(addr.bytes[0..4], raw[10..14]);
    } else {
        addr.flow_info = std.mem.readInt(u32, raw[12..16], .little);
        for (0..8) |i| {
            std.mem.writeInt(u16, addr.bytes[i * 2 ..][0..2], std.mem.readInt(u16, raw[16 + i * 2 ..][0..2], .little), .big);
        }
        addr.scope_id = std.mem.readInt(u32, raw[32..36], .little);
    }
    return addr;
}

fn pollHandles(handles: []const i32, timeout_ns: ?u64) bool {
    var local: [3]i32 = undefined;
    var n: usize = 0;
    for (handles) |handle| {
        local[n] = handle;
        n += 1;
    }
    var timer: i32 = -1;
    if (timeout_ns) |ns| {
        timer = @"subscribe-duration"(ns);
        local[n] = timer;
        n += 1;
    }
    defer if (timer >= 0) @"[resource-drop]pollable"(timer);

    var ret: [8]u8 align(4) = @splat(0);
    poll(&local, n, &ret);
    const ptr_addr = std.mem.readInt(usize, ret[0..4], .little);
    const len = std.mem.readInt(usize, ret[4..8], .little);
    defer if (len > 0) freeGuestSlice(@ptrFromInt(ptr_addr), len * @sizeOf(u32));
    const ready: [*]const u32 = @ptrFromInt(ptr_addr);
    for (ready[0..len]) |idx| {
        if (idx < handles.len) return true;
    }
    return false;
}

fn waitOwnedPollable(handle: i32, timeout_ns: u64) bool {
    defer @"[resource-drop]pollable"(handle);
    return pollHandles(&.{handle}, if (timeout_ns == 0) null else timeout_ns);
}

fn waitSocket(sock: *SocketState, timeout_ns: u64) bool {
    const handle = if (sock.kind == .tcp_socket)
        tcp.@"[method]tcp-socket.subscribe"(sock.handle)
    else
        udp.@"[method]udp-socket.subscribe"(sock.handle);
    return waitOwnedPollable(handle, timeout_ns);
}

fn ensureUdpStreams(sock: *SocketState, remote: ?IpSocketAddress) wasi.errno_t {
    if (sock.udp_in >= 0 and sock.udp_out >= 0) {
        if (std.meta.eql(sock.udp_remote, remote)) return .SUCCESS;
        udp.@"[resource-drop]incoming-datagram-stream"(sock.udp_in);
        udp.@"[resource-drop]outgoing-datagram-stream"(sock.udp_out);
        sock.udp_in = -1;
        sock.udp_out = -1;
    }
    const flat = if (remote) |addr| flatAddress(addr) else @as([12]i32, @splat(0));
    var ret: [12]u8 align(4) = @splat(0);
    udp.@"[method]udp-socket.stream"(
        sock.handle,
        @intFromBool(remote != null),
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
    if (ret[0] != 0) return socketErrorToErrno(ret[4]);
    sock.udp_in = std.mem.readInt(i32, ret[4..8], .little);
    sock.udp_out = std.mem.readInt(i32, ret[8..12], .little);
    sock.udp_remote = remote;
    return .SUCCESS;
}

// ============================================================================
// Stdio & Descriptor Table State
// ============================================================================

const max_fds = 128;

const FdEntry = struct {
    in_use: bool = false,
    is_preopen: bool = false,
    append: bool = false,
    handle: i32 = -1,
    position: u64 = 0,
    preopen_name_ptr: [*]const u8 = undefined,
    preopen_name_len: usize = 0,
    read_stream: i32 = -1,
    read_stream_offset: u64 = 0,
    write_stream: i32 = -1,
    write_stream_offset: u64 = 0,
    write_stream_append: bool = false,
};

var stdin_handle: i32 = -1;
var stdout_handle: i32 = -1;
var stderr_handle: i32 = -1;

var fd_table: [max_fds]FdEntry = @splat(.{});
/// Whether standard input, output, or error was closed, or replaced by `fd_renumber`. If so, the descriptor belongs to
/// what is in `fd_table`, or to a socket, or it is free.
var closed_streams: [3]bool = @splat(false);
var preopens_initialized: bool = false;
var preopens_count: usize = 0;

var cached_args: CanonStringList = .{ .ptr = undefined, .len = 0 };
var args_initialized: bool = false;

var cached_env: CanonEnvList = .{ .ptr = undefined, .len = 0 };
var env_initialized: bool = false;

fn getStdinHandle() i32 {
    if (stdin_handle < 0) {
        stdin_handle = @"get-stdin"();
    }
    return stdin_handle;
}

fn getStdoutHandle() i32 {
    if (stdout_handle < 0) {
        stdout_handle = @"get-stdout"();
    }
    return stdout_handle;
}

fn getStderrHandle() i32 {
    if (stderr_handle < 0) {
        stderr_handle = @"get-stderr"();
    }
    return stderr_handle;
}

fn initPreopens() void {
    if (preopens_initialized) return;
    preopens_initialized = true;

    var list: CanonPreopenList = .{ .ptr = undefined, .len = 0 };
    if (builtin.os.tag == .wasip2) @"get-directories"(&list);

    const count = @min(list.len, max_fds - 3);
    preopens_count = count;
    for (0..count) |i| {
        const entry = list.ptr[i];
        fd_table[3 + i] = .{
            .in_use = true,
            .is_preopen = true,
            .append = false,
            .handle = entry.handle,
            .position = 0,
            .preopen_name_ptr = entry.name_ptr,
            .preopen_name_len = entry.name_len,
        };
    }
}

/// Whether this is standard input, output, or error, not closed, and not a descriptor that has replaced it.
fn isStdStream(fd: wasi.fd_t) bool {
    return fd >= 0 and fd <= 2 and !closed_streams[@intCast(fd)];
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

/// Returns null for the standard streams too.
fn getFdEntry(fd: wasi.fd_t) ?*FdEntry {
    initPreopens();
    if (fd < 0) return null;
    const idx: usize = @intCast(fd);
    if (idx >= max_fds) return null;
    if (!fd_table[idx].in_use) return null;
    return &fd_table[idx];
}

fn dropReadStream(entry: *FdEntry) void {
    if (entry.read_stream >= 0) {
        if (builtin.os.tag == .wasip2) @"[resource-drop]input-stream"(entry.read_stream);
        entry.read_stream = -1;
        entry.read_stream_offset = 0;
    }
}

fn dropWriteStream(entry: *FdEntry) void {
    if (entry.write_stream >= 0) {
        if (builtin.os.tag == .wasip2) @"[resource-drop]output-stream"(entry.write_stream);
        entry.write_stream = -1;
        entry.write_stream_offset = 0;
        entry.write_stream_append = false;
    }
}

fn invalidateStreams(entry: *FdEntry) void {
    dropReadStream(entry);
    dropWriteStream(entry);
}

fn invalidateReadStreamsForEntry(target: *FdEntry) void {
    dropReadStream(target);
    for (&fd_table) |*entry| {
        if (entry.in_use and entry.handle == target.handle) {
            dropReadStream(entry);
        }
    }
}

fn invalidateAllReadStreams() void {
    for (&fd_table) |*entry| {
        if (entry.in_use) {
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
    if (path_len == 0 or path[0] != '/') {
        return .{ .entry = base_entry, .path = path, .path_len = path_len };
    }
    var p = path[0..path_len];
    while (p.len > 0 and p[0] == '/') p = p[1..];

    var best_entry: ?*FdEntry = null;
    var best_len: usize = 0;
    for (0..preopens_count) |i| {
        const pre = &fd_table[3 + i];
        if (!pre.in_use or !pre.is_preopen) continue;
        const raw_name = pre.preopen_name_ptr[0..pre.preopen_name_len];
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

/// The lowest free one, as in POSIX.
fn allocUserFdSlot() ?usize {
    initPreopens();
    for (&fd_table, 0..) |*entry, idx| {
        const fd: wasi.fd_t = @intCast(idx);
        if (!entry.in_use and !isStdStream(fd) and getSocket(fd) == null) return idx;
    }
    return null;
}

// ============================================================================
// WASI Preview 1 Wrapper Functions
// ============================================================================

fn ensureArgs() CanonStringList {
    if (!args_initialized) {
        args_initialized = true;
        @"get-arguments"(&cached_args);
    }
    return cached_args;
}

pub fn args_sizes_get(argc: *usize, argv_buf_size: *usize) callconv(.c) wasi.errno_t {
    const list = ensureArgs();
    var total_bytes: usize = 0;
    for (0..list.len) |i| {
        total_bytes += list.ptr[i].len + 1;
    }
    argc.* = list.len;
    argv_buf_size.* = total_bytes;
    return .SUCCESS;
}

pub fn args_get(argv: [*][*:0]u8, argv_buf: [*]u8) callconv(.c) wasi.errno_t {
    const list = ensureArgs();
    var buf_offset: usize = 0;
    for (0..list.len) |i| {
        const arg = list.ptr[i];
        const dst = argv_buf + buf_offset;
        if (arg.len > 0) {
            @memcpy(dst[0..arg.len], arg.ptr[0..arg.len]);
        }
        dst[arg.len] = 0;
        argv[i] = @ptrCast(dst);
        buf_offset += arg.len + 1;
    }
    return .SUCCESS;
}

fn ensureEnv() CanonEnvList {
    if (!env_initialized) {
        env_initialized = true;
        @"get-environment"(&cached_env);
    }
    return cached_env;
}

pub fn environ_sizes_get(environ_count: *usize, environ_buf_size: *usize) callconv(.c) wasi.errno_t {
    const list = ensureEnv();
    var total_bytes: usize = 0;
    for (0..list.len) |i| {
        const pair = list.ptr[i];
        total_bytes += pair.k_len + 1 + pair.v_len + 1;
    }
    environ_count.* = list.len;
    environ_buf_size.* = total_bytes;
    return .SUCCESS;
}

pub fn environ_get(environ: [*][*:0]u8, environ_buf: [*]u8) callconv(.c) wasi.errno_t {
    const list = ensureEnv();
    var buf_offset: usize = 0;
    for (0..list.len) |i| {
        const pair = list.ptr[i];
        const dst = environ_buf + buf_offset;
        if (pair.k_len > 0) {
            @memcpy(dst[0..pair.k_len], pair.k_ptr[0..pair.k_len]);
        }
        dst[pair.k_len] = '=';
        if (pair.v_len > 0) {
            @memcpy(dst[pair.k_len + 1 ..][0..pair.v_len], pair.v_ptr[0..pair.v_len]);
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
            var dt: CanonDatetime = .{ .seconds = 0, .nanoseconds = 0 };
            wall_clock.resolution(&dt);
            resolution.* = dt.seconds *| std.time.ns_per_s +| dt.nanoseconds;
            return .SUCCESS;
        },
        .MONOTONIC => {
            resolution.* = monotonic_clock.resolution();
            return .SUCCESS;
        },
        else => return .INVAL,
    }
}

pub fn clock_time_get(clock_id: wasi.clockid_t, precision: wasi.timestamp_t, timestamp: *wasi.timestamp_t) callconv(.c) wasi.errno_t {
    _ = precision;
    switch (clock_id) {
        .REALTIME => {
            var dt: CanonDatetime = .{ .seconds = 0, .nanoseconds = 0 };
            wall_clock.now(&dt);
            timestamp.* = dt.seconds *| std.time.ns_per_s +| dt.nanoseconds;
            return .SUCCESS;
        },
        .MONOTONIC => {
            timestamp.* = monotonic_clock.now();
            return .SUCCESS;
        },
        else => return .INVAL,
    }
}

/// Waits until the time of `clock` has come.
pub fn waitClock(clock: wasi.subscription_clock_t) wasi.errno_t {
    const is_absolute = (clock.flags & wasi.SUBSCRIPTION_CLOCK_ABSTIME) != 0;
    const pollable = switch (clock.id) {
        .MONOTONIC => if (is_absolute)
            @"subscribe-instant"(clock.timeout)
        else
            @"subscribe-duration"(clock.timeout),
        .REALTIME => pollable: {
            var duration = clock.timeout;
            if (is_absolute) {
                var now: wasi.timestamp_t = undefined;
                _ = clock_time_get(.REALTIME, 1, &now);
                duration -|= now;
            }
            break :pollable @"subscribe-duration"(duration);
        },
        else => return .INVAL,
    };
    @"[method]pollable.block"(pollable);
    @"[resource-drop]pollable"(pollable);
    return .SUCCESS;
}

pub fn fd_advise(fd: wasi.fd_t, offset: wasi.filesize_t, len: wasi.filesize_t, advice: wasi.advice_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.advise"(entry.handle, offset, len, @backingInt(advice), &ret);
    return descriptorErrorOnlyResult(&ret);
}

pub fn fd_allocate(fd: wasi.fd_t, offset: wasi.filesize_t, len: wasi.filesize_t) callconv(.c) wasi.errno_t {
    _ = offset;
    _ = len;
    _ = getFdEntry(fd) orelse return .BADF;
    return .OPNOTSUPP;
}

pub fn fd_close(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) {
        closed_streams[@intCast(fd)] = true;
        return .SUCCESS;
    }
    if (getSocket(fd) != null) return socketClose(fd);
    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateStreams(entry);
    if (!entry.is_preopen) {
        @"[resource-drop]descriptor"(entry.handle);
        entry.* = .{};
    }
    return .SUCCESS;
}

pub fn fd_datasync(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateStreams(entry);
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.sync-data"(entry.handle, &ret);
    return descriptorErrorOnlyResult(&ret);
}

pub fn fd_fdstat_get(fd: wasi.fd_t, buf: *wasi.fdstat_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) {
        buf.* = .{
            .fs_filetype = stdStreamFiletype(fd),
            .fs_flags = .{},
            .fs_rights_base = if (fd == 0) .{ .FD_READ = true } else .{ .FD_WRITE = true },
            .fs_rights_inheriting = .{},
        };
        return .SUCCESS;
    }

    if (getSocket(fd)) |sock| {
        buf.* = .{
            .fs_filetype = if (sock.kind == .tcp_socket) .SOCKET_STREAM else .SOCKET_DGRAM,
            .fs_flags = .{ .NONBLOCK = sock.nonblocking },
            .fs_rights_base = .{
                .FD_READ = true,
                .FD_WRITE = true,
                .POLL_FD_READWRITE = true,
                .SOCK_SHUTDOWN = true,
                .SOCK_ACCEPT = sock.kind == .tcp_socket,
            },
            .fs_rights_inheriting = .{},
        };
        return .SUCCESS;
    }

    const entry = getFdEntry(fd) orelse return .BADF;

    var type_ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.get-type"(entry.handle, &type_ret);
    if (type_ret[0] != 0) return errorCodeToErrno(type_ret[1]);
    const filetype = descriptorTypeToFiletype(type_ret[1]);

    var flags_ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.get-flags"(entry.handle, &flags_ret);
    if (flags_ret[0] != 0) return errorCodeToErrno(flags_ret[1]);
    const dflags = flags_ret[1];

    const fs_flags: wasi.fdflags_t = .{
        .APPEND = entry.append,
        .DSYNC = (dflags & 8) != 0,
        .NONBLOCK = false,
        .RSYNC = (dflags & 16) != 0,
        .SYNC = (dflags & 4) != 0,
    };

    var rights_base: wasi.rights_t = @bitCast(@as(u64, std.math.maxInt(u64)));
    if ((dflags & 1) == 0) rights_base.FD_READ = false;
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
    if (getSocket(fd)) |sock| {
        sock.nonblocking = flags.NONBLOCK;
        return .SUCCESS;
    }
    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateStreams(entry);
    entry.append = flags.APPEND;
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

    if (getSocket(fd)) |sock| {
        buf.* = .{
            .dev = 0,
            .ino = @intCast(fd),
            .filetype = if (sock.kind == .tcp_socket) .SOCKET_STREAM else .SOCKET_DGRAM,
            .nlink = 1,
            .size = 0,
            .atim = 0,
            .mtim = 0,
            .ctim = 0,
        };
        return .SUCCESS;
    }

    const entry = getFdEntry(fd) orelse return .BADF;
    var ret: [104]u8 align(8) = @splat(0);
    @"[method]descriptor.stat"(entry.handle, &ret);
    if (ret[0] != 0) return errorCodeToErrno(ret[8]);
    writeFilestatFromDescriptorStat(&ret, buf);

    var hash_ret: [24]u8 align(8) = @splat(0);
    @"[method]descriptor.metadata-hash"(entry.handle, &hash_ret);
    if (hash_ret[0] == 0) {
        const lower = std.mem.readInt(u64, hash_ret[8..16], .little);
        const upper = std.mem.readInt(u64, hash_ret[16..24], .little);
        buf.dev = upper;
        buf.ino = lower;
    }
    return .SUCCESS;
}

pub fn fd_filestat_set_size(fd: wasi.fd_t, st_size: wasi.filesize_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateStreams(entry);
    invalidateAllReadStreams();
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.set-size"(entry.handle, st_size, &ret);
    return descriptorErrorOnlyResult(&ret);
}

pub fn fd_filestat_set_times(
    fd: wasi.fd_t,
    st_atim: wasi.timestamp_t,
    st_mtim: wasi.timestamp_t,
    fstflags: wasi.fstflags_t,
) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    const ts = decodeFstTimestamps(st_atim, st_mtim, fstflags) orelse return .INVAL;
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.set-times"(
        entry.handle,
        ts.atim.tag,
        ts.atim.sec,
        ts.atim.nsec,
        ts.mtim.tag,
        ts.mtim.sec,
        ts.mtim.nsec,
        &ret,
    );
    return descriptorErrorOnlyResult(&ret);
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

    var stream_ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.read-via-stream"(entry.handle, offset, &stream_ret);
    if (stream_ret[0] != 0) return errorCodeToErrno(stream_ret[4]);
    const stream = std.mem.readInt(i32, stream_ret[4..8], .little);
    defer @"[resource-drop]input-stream"(stream);

    var total: usize = 0;
    for (0..iovs_len) |i| {
        const iov = iovs[i];
        if (iov.len == 0) continue;

        var read_ret: [12]u8 align(4) = @splat(0);
        @"[method]input-stream.blocking-read"(stream, iov.len, &read_ret);
        if (read_ret[0] != 0) {
            if (read_ret[4] == 1) break; // stream-error::closed (EOF)
            @"[resource-drop]error"(std.mem.readInt(i32, read_ret[8..12], .little));
            nread.* = total;
            return .IO;
        }

        const ptr_addr = std.mem.readInt(usize, read_ret[4..8], .little);
        const len = std.mem.readInt(usize, read_ret[8..12], .little);
        const copy_len = @min(len, iov.len);
        if (copy_len > 0) {
            const ptr: [*]u8 = @ptrFromInt(ptr_addr);
            @memcpy(iov.base[0..copy_len], ptr[0..copy_len]);
        }
        if (len > 0) {
            freeGuestSlice(@ptrFromInt(ptr_addr), len);
        }
        total += copy_len;
        if (copy_len < iov.len) break;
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
        @memcpy(path[0..copy_len], entry.preopen_name_ptr[0..copy_len]);
    }
    return .SUCCESS;
}

/// The reason why writing to a stream failed, from its `stream-error`.
fn writeErrorToErrno(stream_error: *const [8]u8) wasi.errno_t {
    if (stream_error[0] == 1) return .PIPE; // closed
    const handle = std.mem.readInt(i32, stream_error[4..8], .little);
    defer @"[resource-drop]error"(handle);
    var code: [2]u8 = undefined;
    @"filesystem-error-code"(handle, &code);
    return if (code[0] == 1) errorCodeToErrno(code[1]) else .IO;
}

/// After an error, `nwritten` is how much was written before it.
fn writeOutputStreamIovs(stream: i32, iovs: [*]const wasi.ciovec_t, iovs_len: usize, nwritten: *usize) wasi.errno_t {
    var non_empty_count: usize = 0;
    var single_iov: wasi.ciovec_t = .{ .base = undefined, .len = 0 };
    for (0..iovs_len) |i| {
        const iov = iovs[i];
        if (iov.len > 0) {
            non_empty_count += 1;
            single_iov = iov;
        }
    }
    if (non_empty_count == 0) {
        nwritten.* = 0;
        return .SUCCESS;
    }
    if (non_empty_count == 1 and single_iov.len <= 4096) {
        var write_ret: [12]u8 align(4) = @splat(0);
        @"[method]output-stream.blocking-write-and-flush"(stream, single_iov.base, single_iov.len, &write_ret);
        if (write_ret[0] != 0) {
            nwritten.* = 0;
            return writeErrorToErrno(write_ret[4..12]);
        }
        nwritten.* = single_iov.len;
        return .SUCCESS;
    }

    var total: usize = 0;
    for (0..iovs_len) |i| {
        const iov = iovs[i];
        var off: usize = 0;
        while (off < iov.len) {
            var check_ret: [16]u8 align(8) = @splat(0);
            @"[method]output-stream.check-write"(stream, &check_ret);
            if (check_ret[0] != 0) return writeErrorToErrno(check_ret[8..16]);
            const permit = std.mem.readInt(u64, check_ret[8..16], .little);
            if (permit == 0) {
                const pollable = @"[method]output-stream.subscribe"(stream);
                @"[method]pollable.block"(pollable);
                @"[resource-drop]pollable"(pollable);
                continue;
            }
            // Only now it is known that the writes before this one did not fail.
            nwritten.* = total;
            const chunk: usize = @intCast(@min(@as(u64, iov.len - off), permit));
            var write_ret: [12]u8 align(4) = @splat(0);
            @"[method]output-stream.write"(stream, iov.base + off, chunk, &write_ret);
            if (write_ret[0] != 0) return writeErrorToErrno(write_ret[4..12]);
            off += chunk;
            total += chunk;
        }
    }
    if (total > 0) {
        var flush_ret: [12]u8 align(4) = @splat(0);
        @"[method]output-stream.blocking-flush"(stream, &flush_ret);
        if (flush_ret[0] != 0) return writeErrorToErrno(flush_ret[4..12]);
    }
    nwritten.* = total;
    return .SUCCESS;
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
    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateReadStreamsForEntry(entry);

    var stream_ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.write-via-stream"(entry.handle, offset, &stream_ret);
    if (stream_ret[0] != 0) return errorCodeToErrno(stream_ret[4]);
    const stream = std.mem.readInt(i32, stream_ret[4..8], .little);
    defer @"[resource-drop]output-stream"(stream);

    return writeOutputStreamIovs(stream, iovs, iovs_len, nwritten);
}

/// Reads from standard input.
pub fn readStdin(iovs: [*]const wasi.iovec_t, iovs_len: usize, nread: *usize) wasi.errno_t {
    nread.* = 0;
    const stream = getStdinHandle();
    for (0..iovs_len) |i| {
        const iov = iovs[i];
        if (iov.len == 0) continue;

        var read_ret: [12]u8 align(4) = @splat(0);
        @"[method]input-stream.blocking-read"(stream, iov.len, &read_ret);
        if (read_ret[0] != 0) {
            if (read_ret[4] == 1) return .SUCCESS; // stream-error::closed (EOF)
            @"[resource-drop]error"(std.mem.readInt(i32, read_ret[8..12], .little));
            return .IO;
        }

        const ptr_addr = std.mem.readInt(usize, read_ret[4..8], .little);
        const len = std.mem.readInt(usize, read_ret[8..12], .little);
        const copy_len = @min(len, iov.len);
        if (copy_len > 0) {
            const ptr: [*]u8 = @ptrFromInt(ptr_addr);
            @memcpy(iov.base[0..copy_len], ptr[0..copy_len]);
        }
        if (len > 0) {
            freeGuestSlice(@ptrFromInt(ptr_addr), len);
        }
        nread.* = copy_len;
        return .SUCCESS;
    }
    return .SUCCESS;
}

pub fn fd_read(
    fd: wasi.fd_t,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    nread: *usize,
) callconv(.c) wasi.errno_t {
    nread.* = 0;
    if (fd == 0 and isStdStream(fd)) return readStdin(iovs, iovs_len, nread);

    if (getSocket(fd)) |sock| {
        var flags: SockMsgFlags = .{};
        return if (sock.kind == .tcp_socket)
            tcpRead(sock, iovs, iovs_len, flags, nread)
        else
            udpRead(sock, iovs, iovs_len, flags, nread, &flags, null);
    }

    const entry = getFdEntry(fd) orelse return .BADF;
    dropWriteStream(entry);

    if (entry.read_stream < 0 or entry.read_stream_offset != entry.position) {
        dropReadStream(entry);
        var stream_ret: [8]u8 align(4) = @splat(0);
        @"[method]descriptor.read-via-stream"(entry.handle, entry.position, &stream_ret);
        if (stream_ret[0] != 0) return errorCodeToErrno(stream_ret[4]);
        entry.read_stream = std.mem.readInt(i32, stream_ret[4..8], .little);
        entry.read_stream_offset = entry.position;
    }

    var total: usize = 0;
    for (0..iovs_len) |i| {
        const iov = iovs[i];
        if (iov.len == 0) continue;

        var read_ret: [12]u8 align(4) = @splat(0);
        @"[method]input-stream.blocking-read"(entry.read_stream, iov.len, &read_ret);
        if (read_ret[0] != 0) {
            if (read_ret[4] == 1) {
                dropReadStream(entry);
                break; // stream-error::closed (EOF)
            }
            @"[resource-drop]error"(std.mem.readInt(i32, read_ret[8..12], .little));
            dropReadStream(entry);
            if (total > 0) break;
            return .IO;
        }

        const ptr_addr = std.mem.readInt(usize, read_ret[4..8], .little);
        const len = std.mem.readInt(usize, read_ret[8..12], .little);
        const copy_len = @min(len, iov.len);
        if (copy_len > 0) {
            const ptr: [*]u8 = @ptrFromInt(ptr_addr);
            @memcpy(iov.base[0..copy_len], ptr[0..copy_len]);
        }
        if (len > 0) {
            freeGuestSlice(@ptrFromInt(ptr_addr), len);
        }
        total += copy_len;
        if (copy_len < iov.len) break;
    }

    entry.position += total;
    if (entry.read_stream >= 0) {
        entry.read_stream_offset += total;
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

    var stream_ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.read-directory"(entry.handle, &stream_ret);
    if (stream_ret[0] != 0) return errorCodeToErrno(stream_ret[4]);
    const stream = std.mem.readInt(i32, stream_ret[4..8], .little);
    defer @"[resource-drop]directory-entry-stream"(stream);

    var idx: u64 = 0;
    var used: usize = 0;
    while (true) {
        var entry_ret: [20]u8 align(4) = @splat(0);
        @"[method]directory-entry-stream.read-directory-entry"(stream, &entry_ret);
        if (entry_ret[0] != 0) {
            return errorCodeToErrno(entry_ret[4]);
        }
        if (entry_ret[4] == 0) break; // option::none

        const dtype = entry_ret[8];
        const name_addr = std.mem.readInt(usize, entry_ret[12..16], .little);
        const name_len = std.mem.readInt(usize, entry_ret[16..20], .little);
        defer if (name_len > 0) freeGuestSlice(@ptrFromInt(name_addr), name_len);

        if (idx < cookie) {
            idx += 1;
            continue;
        }

        const name_ptr: [*]const u8 = @ptrFromInt(name_addr);
        var d_ino: u64 = 0;
        var hash_ret: [24]u8 align(8) = @splat(0);
        @"[method]descriptor.metadata-hash-at"(entry.handle, 0, name_ptr, name_len, &hash_ret);
        if (hash_ret[0] == 0) {
            d_ino = std.mem.readInt(u64, hash_ret[8..16], .little);
        }

        var dirent_bytes: [24]u8 = @splat(0);
        std.mem.writeInt(u64, dirent_bytes[0..8], idx + 1, .little);
        std.mem.writeInt(u64, dirent_bytes[8..16], d_ino, .little);
        std.mem.writeInt(u32, dirent_bytes[16..20], @intCast(name_len), .little);
        dirent_bytes[20] = @backingInt(descriptorTypeToFiletype(dtype));

        const copy_hdr = @min(dirent_bytes.len, buf_len - used);
        if (copy_hdr > 0) {
            @memcpy(buf[used..][0..copy_hdr], dirent_bytes[0..copy_hdr]);
            used += copy_hdr;
        }

        const copy_name = @min(name_len, buf_len - used);
        if (copy_name > 0) {
            @memcpy(buf[used..][0..copy_name], name_ptr[0..copy_name]);
            used += copy_name;
        }

        idx += 1;
        if (used == buf_len) break;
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
    const from_entry = getFdEntry(from) orelse return .BADF;
    if (to < 0) return .BADF;
    const to_idx: usize = @intCast(to);
    if (to_idx >= max_fds) return .BADF;
    if (from_entry.is_preopen or fd_table[to_idx].is_preopen) return .OPNOTSUPP;

    invalidateStreams(from_entry);
    if (fd_table[to_idx].in_use) {
        invalidateStreams(&fd_table[to_idx]);
        @"[resource-drop]descriptor"(fd_table[to_idx].handle);
    }

    fd_table[to_idx] = from_entry.*;
    from_entry.* = .{};
    if (to_idx < closed_streams.len) {
        closed_streams[to_idx] = true;
        _ = socketClose(to);
    }
    return .SUCCESS;
}

pub fn fd_seek(
    fd: wasi.fd_t,
    offset: wasi.filedelta_t,
    whence: wasi.whence_t,
    newoffset: *wasi.filesize_t,
) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) return .SPIPE;
    const entry = getFdEntry(fd) orelse return .BADF;

    const base: i64 = switch (whence) {
        .SET => 0,
        .CUR => @intCast(entry.position),
        .END => blk: {
            if (builtin.os.tag != .wasip2) return .NOSYS;
            dropWriteStream(entry);
            var stat_ret: [104]u8 align(8) = @splat(0);
            @"[method]descriptor.stat"(entry.handle, &stat_ret);
            if (stat_ret[0] != 0) return errorCodeToErrno(stat_ret[8]);
            break :blk @intCast(std.mem.readInt(u64, stat_ret[24..32], .little));
        },
    };

    const target = std.math.add(i64, base, offset) catch return .OVERFLOW;
    if (target < 0) return .INVAL;
    const new_pos: u64 = @intCast(target);
    if (new_pos != entry.position) {
        invalidateStreams(entry);
        entry.position = new_pos;
    }
    newoffset.* = entry.position;
    return .SUCCESS;
}

pub fn fd_sync(fd: wasi.fd_t) callconv(.c) wasi.errno_t {
    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateStreams(entry);
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.sync"(entry.handle, &ret);
    return descriptorErrorOnlyResult(&ret);
}

pub fn fd_tell(fd: wasi.fd_t, newoffset: *wasi.filesize_t) callconv(.c) wasi.errno_t {
    if (isStdStream(fd)) return .SPIPE;
    const entry = getFdEntry(fd) orelse return .BADF;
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
        const stream = if (fd == 1) getStdoutHandle() else getStderrHandle();
        return writeOutputStreamIovs(stream, iovs, iovs_len, nwritten);
    }

    if (getSocket(fd)) |sock| {
        return if (sock.kind == .tcp_socket)
            tcpWrite(sock, iovs, iovs_len, .{}, nwritten)
        else
            udpWrite(sock, iovs, iovs_len, .{}, null, nwritten);
    }

    const entry = getFdEntry(fd) orelse return .BADF;
    invalidateReadStreamsForEntry(entry);
    if (entry.append) {
        dropWriteStream(entry);
        var stream_ret: [8]u8 align(4) = @splat(0);
        @"[method]descriptor.append-via-stream"(entry.handle, &stream_ret);
        if (stream_ret[0] != 0) return errorCodeToErrno(stream_ret[4]);
        const stream = std.mem.readInt(i32, stream_ret[4..8], .little);
        defer @"[resource-drop]output-stream"(stream);

        const err = writeOutputStreamIovs(stream, iovs, iovs_len, nwritten);
        if (err == .SUCCESS) {
            var stat_ret: [104]u8 align(8) = @splat(0);
            @"[method]descriptor.stat"(entry.handle, &stat_ret);
            if (stat_ret[0] == 0) {
                entry.position = std.mem.readInt(u64, stat_ret[24..32], .little);
            } else {
                entry.position += nwritten.*;
            }
        }
        return err;
    }

    if (entry.write_stream < 0 or entry.write_stream_append or entry.write_stream_offset != entry.position) {
        dropWriteStream(entry);
        var stream_ret: [8]u8 align(4) = @splat(0);
        @"[method]descriptor.write-via-stream"(entry.handle, entry.position, &stream_ret);
        if (stream_ret[0] != 0) return errorCodeToErrno(stream_ret[4]);
        entry.write_stream = std.mem.readInt(i32, stream_ret[4..8], .little);
        entry.write_stream_offset = entry.position;
        entry.write_stream_append = false;
    }

    const err = writeOutputStreamIovs(entry.write_stream, iovs, iovs_len, nwritten);
    if (err == .SUCCESS) {
        entry.position += nwritten.*;
        entry.write_stream_offset += nwritten.*;
    } else {
        dropWriteStream(entry);
        if (nwritten.* > 0) {
            entry.position += nwritten.*;
            return .SUCCESS;
        }
    }
    return err;
}

pub fn path_create_directory(fd: wasi.fd_t, path: [*]const u8, path_len: usize) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    if (resolved.path_len == 1 and resolved.path[0] == '.') return .EXIST;
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.create-directory-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret);
    return descriptorErrorOnlyResult(&ret);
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
    var ret: [104]u8 align(8) = @splat(0);
    @"[method]descriptor.stat-at"(resolved.entry.handle, path_flags, resolved.path, resolved.path_len, &ret);
    if (ret[0] != 0) return errorCodeToErrno(ret[8]);
    writeFilestatFromDescriptorStat(&ret, buf);

    var hash_ret: [24]u8 align(8) = @splat(0);
    @"[method]descriptor.metadata-hash-at"(resolved.entry.handle, path_flags, resolved.path, resolved.path_len, &hash_ret);
    if (hash_ret[0] == 0) {
        const lower = std.mem.readInt(u64, hash_ret[8..16], .little);
        const upper = std.mem.readInt(u64, hash_ret[16..24], .little);
        buf.dev = upper;
        buf.ino = lower;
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
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.set-times-at"(
        resolved.entry.handle,
        path_flags,
        resolved.path,
        resolved.path_len,
        ts.atim.tag,
        ts.atim.sec,
        ts.atim.nsec,
        ts.mtim.tag,
        ts.mtim.sec,
        ts.mtim.nsec,
        &ret,
    );
    return descriptorErrorOnlyResult(&ret);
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
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.link-at"(
        old_resolved.entry.handle,
        path_flags,
        old_resolved.path,
        old_resolved.path_len,
        new_resolved.entry.handle,
        new_resolved.path,
        new_resolved.path_len,
        &ret,
    );
    return descriptorErrorOnlyResult(&ret);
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

    const path_flags = translateLookupFlags(dirflags);
    const open_flags = translateOpenFlags(oflags);
    const desc_flags = translateDescriptorFlags(fs_rights_base, oflags, fs_flags);

    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.open-at"(
        resolved.entry.handle,
        path_flags,
        resolved.path,
        resolved.path_len,
        open_flags,
        desc_flags,
        &ret,
    );
    if (ret[0] != 0 and (desc_flags & 32) != 0) {
        var fallback_flags = desc_flags & ~@as(u32, 32);
        if (fallback_flags == 0) fallback_flags = 1;
        ret = @splat(0);
        @"[method]descriptor.open-at"(
            resolved.entry.handle,
            path_flags,
            resolved.path,
            resolved.path_len,
            open_flags,
            fallback_flags,
            &ret,
        );
    }
    if (ret[0] != 0) return errorCodeToErrno(ret[4]);

    const new_handle = std.mem.readInt(i32, ret[4..8], .little);
    fd_table[slot_idx] = .{
        .in_use = true,
        .is_preopen = false,
        .append = fs_flags.APPEND,
        .handle = new_handle,
        .position = 0,
    };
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
    var ret: [12]u8 align(4) = @splat(0);
    @"[method]descriptor.readlink-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret);
    if (ret[0] != 0) return errorCodeToErrno(ret[4]);

    const ptr_addr = std.mem.readInt(usize, ret[4..8], .little);
    const len = std.mem.readInt(usize, ret[8..12], .little);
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
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.remove-directory-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret);
    return descriptorErrorOnlyResult(&ret);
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
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.rename-at"(
        old_resolved.entry.handle,
        old_resolved.path,
        old_resolved.path_len,
        new_resolved.entry.handle,
        new_resolved.path,
        new_resolved.path_len,
        &ret,
    );
    return descriptorErrorOnlyResult(&ret);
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
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.symlink-at"(resolved.entry.handle, old_path, old_path_len, resolved.path, resolved.path_len, &ret);
    return descriptorErrorOnlyResult(&ret);
}

pub fn path_unlink_file(fd: wasi.fd_t, path: [*]const u8, path_len: usize) callconv(.c) wasi.errno_t {
    const resolved = resolvePathEntry(fd, path, path_len) orelse return .BADF;
    if (!std.unicode.utf8ValidateSlice(path[0..path_len])) return .ILSEQ;
    var ret: [8]u8 align(4) = @splat(0);
    @"[method]descriptor.unlink-file-at"(resolved.entry.handle, resolved.path, resolved.path_len, &ret);
    return descriptorErrorOnlyResult(&ret);
}

fn finishSocketOperation(sock: *SocketState, comptime finish: anytype, timeout_ns: u64) wasi.errno_t {
    while (true) {
        var ret: [2]u8 = @splat(0);
        finish(sock.handle, &ret);
        const err = socketResult2(&ret);
        if (err != .AGAIN) return err;
        if (!waitSocket(sock, timeout_ns)) return .AGAIN;
    }
}

fn bindSocket(sock: *SocketState, addr: IpSocketAddress) wasi.errno_t {
    if (sock.state != .unbound) return .INVAL;
    if (addr.family != sock.family) return .AFNOSUPPORT;
    const flat = flatAddress(addr);
    var ret: [2]u8 = @splat(0);
    if (sock.kind == .tcp_socket) {
        tcp.@"[method]tcp-socket.start-bind"(
            sock.handle,
            ensureNetwork(),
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
    } else {
        udp.@"[method]udp-socket.start-bind"(
            sock.handle,
            ensureNetwork(),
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
    }
    const start_err = socketResult2(&ret);
    if (start_err != .SUCCESS) return start_err;
    const err = if (sock.kind == .tcp_socket)
        finishSocketOperation(sock, tcp.@"[method]tcp-socket.finish-bind", 0)
    else
        finishSocketOperation(sock, udp.@"[method]udp-socket.finish-bind", 0);
    if (err == .SUCCESS) sock.state = .bound;
    return err;
}

fn bindUdpImplicit(sock: *SocketState) wasi.errno_t {
    if (sock.state != .unbound) return .SUCCESS;
    return bindSocket(sock, .{ .family = sock.family });
}

fn finishTcpConnect(sock: *SocketState, block: bool) wasi.errno_t {
    while (true) {
        var ret: [12]u8 align(4) = @splat(0);
        tcp.@"[method]tcp-socket.finish-connect"(sock.handle, &ret);
        if (ret[0] == 0) {
            sock.input = std.mem.readInt(i32, ret[4..8], .little);
            sock.output = std.mem.readInt(i32, ret[8..12], .little);
            sock.state = .connected;
            sock.pending_error = .SUCCESS;
            return .SUCCESS;
        }
        const err = socketErrorToErrno(ret[4]);
        if (err != .AGAIN) {
            sock.state = .closed;
            if (!block) sock.pending_error = err;
            return err;
        }
        if (!block) return .INPROGRESS;
        if (!waitSocket(sock, sock.sndtimeo_ns)) {
            if (sock.sndtimeo_ns == 0) return .AGAIN;
            sock.state = .closed;
            return .TIMEDOUT;
        }
    }
}

fn tcpRead(
    sock: *SocketState,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_read: *usize,
) wasi.errno_t {
    out_read.* = 0;
    const connect_err = requireConnected(sock, !sock.nonblocking and !flags.dontwait);
    if (connect_err != .SUCCESS) return connect_err;
    if (flags.peek) return tcpPeek(sock, iovs[0..iovs_len], flags, out_read);
    const should_block = !sock.nonblocking and !flags.dontwait;
    const want_all = flags.waitall;

    var iov_index: usize = 0;
    var iov_offset: usize = 0;
    while (iov_index < iovs_len) {
        const iov = iovs[iov_index];
        if (iov_offset == iov.len) {
            iov_index += 1;
            iov_offset = 0;
            continue;
        }

        if (sock.peek_data) |data| {
            const available = data.len - sock.peek_offset;
            const take = @min(available, iov.len - iov_offset);
            @memcpy(iov.base[iov_offset..][0..take], data[sock.peek_offset..][0..take]);
            out_read.* += take;
            iov_offset += take;
            sock.peek_offset += take;
            if (sock.peek_offset == data.len) {
                std.heap.wasm_allocator.free(data);
                sock.peek_data = null;
                sock.peek_offset = 0;
            }
            if (!want_all) return .SUCCESS;
            continue;
        }
        if (sock.recv_error != .SUCCESS) {
            if (out_read.* > 0) return .SUCCESS;
            return takeError(&sock.recv_error);
        }
        if (sock.rd_eof) return .SUCCESS;

        var ret: [12]u8 align(4) = @splat(0);
        @"[method]input-stream.read"(sock.input, iov.len - iov_offset, &ret);
        if (ret[0] != 0) {
            endTcpInput(sock, &ret);
            continue;
        }
        const ptr_addr = std.mem.readInt(usize, ret[4..8], .little);
        const len = std.mem.readInt(usize, ret[8..12], .little);
        defer if (len > 0) freeGuestSlice(@ptrFromInt(ptr_addr), len);
        if (len == 0) {
            if (!should_block) return if (out_read.* > 0) .SUCCESS else .AGAIN;
            const pollable = @"[method]input-stream.subscribe"(sock.input);
            if (!waitOwnedPollable(pollable, sock.rcvtimeo_ns))
                return if (out_read.* > 0) .SUCCESS else .AGAIN;
            continue;
        }

        const src: [*]const u8 = @ptrFromInt(ptr_addr);
        const take = @min(len, iov.len - iov_offset);
        @memcpy(iov.base[iov_offset..][0..take], src[0..take]);
        out_read.* += take;
        iov_offset += take;
        if (!want_all) return .SUCCESS;
    }
    return .SUCCESS;
}

fn tcpPeek(sock: *SocketState, iovs: []const wasi.iovec_t, flags: SockMsgFlags, out_read: *usize) wasi.errno_t {
    var wanted: usize = 0;
    for (iovs) |iov| wanted +|= iov.len;
    if (wanted == 0) return .SUCCESS;
    const enough = if (flags.waitall) @min(wanted, max_peek) else 1;
    var data: []const u8 = "";
    while (true) {
        prefetchTcp(sock) catch return .NOMEM;
        if (sock.peek_data) |cached| data = cached[sock.peek_offset..];
        if (data.len >= enough or sock.rd_eof or sock.nonblocking or flags.dontwait) break;
        if (!waitOwnedPollable(@"[method]input-stream.subscribe"(sock.input), sock.rcvtimeo_ns)) break;
    }
    if (data.len == 0) {
        if (sock.recv_error != .SUCCESS) return takeError(&sock.recv_error);
        return if (sock.rd_eof) .SUCCESS else .AGAIN;
    }
    for (iovs) |iov| {
        const take = @min(iov.len, data.len - out_read.*);
        @memcpy(iov.base[0..take], data[out_read.*..][0..take]);
        out_read.* += take;
    }
    return .SUCCESS;
}

/// Finishes a connection that was started without waiting.
fn requireConnected(sock: *SocketState, block: bool) wasi.errno_t {
    if (sock.state == .connecting) switch (finishTcpConnect(sock, block)) {
        .SUCCESS => {},
        .INPROGRESS => return .AGAIN,
        else => |err| {
            sock.pending_error = .SUCCESS;
            return err;
        },
    };
    if (sock.state == .connected) return .SUCCESS;
    if (sock.pending_error != .SUCCESS) return takeError(&sock.pending_error);
    return .NOTCONN;
}

/// Notes why a read from the host failed. There is nothing more to read after that.
fn endTcpInput(sock: *SocketState, ret: *const [12]u8) void {
    sock.rd_eof = true;
    if (ret[4] == 0) {
        @"[resource-drop]error"(std.mem.readInt(i32, ret[8..12], .little));
        if (sock.broken == .no) sock.broken = .yes;
    }
    // The host may have given the error to the output stream instead.
    if (!sock.wr_closed and sock.broken == .no) _ = checkTcpWrite(sock);
    if (sock.broken == .yes) sock.recv_error = .CONNRESET;
}

/// The number of bytes that the host accepts now, or null if it accepts no more data at all.
fn checkTcpWrite(sock: *SocketState) ?u64 {
    var ret: [16]u8 align(8) = @splat(0);
    @"[method]output-stream.check-write"(sock.output, &ret);
    if (ret[0] == 0) return std.mem.readInt(u64, ret[8..16], .little);
    if (ret[8] == 0) {
        @"[resource-drop]error"(std.mem.readInt(i32, ret[12..16], .little));
        if (sock.broken == .no) sock.broken = .yes;
    }
    return null;
}

/// Handles the result of `write` and `flush`.
fn tcpWriteResult(sock: *SocketState, ret: *const [12]u8) wasi.errno_t {
    if (ret[0] != 0 and ret[4] == 0 and sock.broken == .no) sock.broken = .yes;
    return streamResultToErrno(ret);
}

/// How much data `MSG_PEEK`, `FIONREAD` and `poll` take from the host before the program reads it.
const max_peek = 64 * 1024;

fn takeError(err: *wasi.errno_t) wasi.errno_t {
    defer err.* = .SUCCESS;
    return err.*;
}

/// Moves data that has already arrived into `peek_data`, up to a limit, without waiting. The
/// limit keeps the host from taking more data than the program wants to read.
fn prefetchTcp(sock: *SocketState) error{OutOfMemory}!void {
    const cached: []const u8 = if (sock.peek_data) |data| data[sock.peek_offset..] else "";
    if (sock.rd_eof or cached.len >= max_peek) return;
    var ret: [12]u8 align(4) = @splat(0);
    @"[method]input-stream.read"(sock.input, max_peek - cached.len, &ret);
    if (ret[0] != 0) return endTcpInput(sock, &ret);
    const ptr_addr = std.mem.readInt(usize, ret[4..8], .little);
    const len = std.mem.readInt(usize, ret[8..12], .little);
    if (len == 0) return;
    const arrived: [*]const u8 = @ptrFromInt(ptr_addr);
    defer freeGuestSlice(@ptrFromInt(ptr_addr), len);
    const combined = try std.mem.concat(std.heap.wasm_allocator, u8, &.{ cached, arrived[0..len] });
    if (sock.peek_data) |old| std.heap.wasm_allocator.free(old);
    sock.peek_data = combined;
    sock.peek_offset = 0;
}

fn reportBroken(sock: *SocketState, err: wasi.errno_t) wasi.errno_t {
    sock.broken = .reported;
    return err;
}

fn tcpWrite(
    sock: *SocketState,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_written: *usize,
) wasi.errno_t {
    out_written.* = 0;
    const connect_err = requireConnected(sock, !sock.nonblocking and !flags.dontwait);
    if (connect_err != .SUCCESS) return connect_err;
    if (sock.wr_closed) return .PIPE;
    if (sock.send_error != .SUCCESS) return reportBroken(sock, takeError(&sock.send_error));
    const should_block = !sock.nonblocking and !flags.dontwait;
    for (0..iovs_len) |i| {
        const iov = iovs[i];
        var off: usize = 0;
        while (off < iov.len) {
            const permit = checkTcpWrite(sock) orelse return if (out_written.* > 0) .SUCCESS else reportBroken(sock, .PIPE);
            if (permit == 0) {
                if (!should_block) return if (out_written.* > 0) .SUCCESS else .AGAIN;
                const pollable = @"[method]output-stream.subscribe"(sock.output);
                if (!waitOwnedPollable(pollable, sock.sndtimeo_ns))
                    return if (out_written.* > 0) .SUCCESS else .AGAIN;
                continue;
            }
            const chunk: usize = @intCast(@min(permit, iov.len - off));
            var ret: [12]u8 align(4) = @splat(0);
            @"[method]output-stream.write"(sock.output, iov.base + off, chunk, &ret);
            const write_err = tcpWriteResult(sock, &ret);
            if (write_err != .SUCCESS) return if (out_written.* > 0) .SUCCESS else reportBroken(sock, write_err);
            off += chunk;
            out_written.* += chunk;
        }
    }
    if (!should_block or out_written.* == 0) return .SUCCESS;

    // The host has the data now, but would drop what it has not sent yet if the program exits.
    // From here on the call succeeds, or the program would send the same data again.
    var ret: [12]u8 align(4) = @splat(0);
    if (sock.sndtimeo_ns == 0) {
        @"[method]output-stream.blocking-flush"(sock.output, &ret);
        sock.send_error = tcpWriteResult(sock, &ret);
        return .SUCCESS;
    }
    @"[method]output-stream.flush"(sock.output, &ret);
    sock.send_error = tcpWriteResult(sock, &ret);
    if (sock.send_error == .SUCCESS)
        _ = waitOwnedPollable(@"[method]output-stream.subscribe"(sock.output), sock.sndtimeo_ns);
    return .SUCCESS;
}

const AbiIpv4SocketAddress = extern struct {
    port: u16,
    address: [4]u8,
};

const AbiIpv6SocketAddress = extern struct {
    port: u16,
    flow_info: u32,
    address: [8]u16,
    scope_id: u32,
};

const AbiIpSocketAddress = extern struct {
    tag: u8,
    value: extern union {
        ipv4: AbiIpv4SocketAddress,
        ipv6: AbiIpv6SocketAddress,
    },
};

const AbiOptionalSocketAddress = extern struct {
    is_some: bool,
    value: AbiIpSocketAddress,
};

const AbiBytes = extern struct {
    ptr: [*]u8,
    len: usize,
};

const AbiIncomingDatagram = extern struct {
    data: AbiBytes,
    remote_address: AbiIpSocketAddress,
};

const AbiOutgoingDatagram = extern struct {
    data: AbiBytes,
    remote_address: AbiOptionalSocketAddress,
};

comptime {
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@sizeOf(AbiIpSocketAddress) == 32);
        std.debug.assert(@sizeOf(AbiIncomingDatagram) == 40);
        std.debug.assert(@sizeOf(AbiOutgoingDatagram) == 44);
    }
}

fn toAbiAddress(addr: IpSocketAddress) AbiIpSocketAddress {
    if (addr.family == .ipv4) {
        return .{ .tag = 0, .value = .{ .ipv4 = .{ .port = addr.port, .address = addr.bytes[0..4].* } } };
    }
    var words: [8]u16 = undefined;
    for (0..8) |i| words[i] = std.mem.readInt(u16, addr.bytes[i * 2 ..][0..2], .big);
    return .{ .tag = 1, .value = .{ .ipv6 = .{
        .port = addr.port,
        .flow_info = addr.flow_info,
        .address = words,
        .scope_id = addr.scope_id,
    } } };
}

fn fromAbiAddress(addr: AbiIpSocketAddress) IpSocketAddress {
    if (addr.tag == 0) {
        var out: IpSocketAddress = .{ .family = .ipv4, .port = addr.value.ipv4.port };
        @memcpy(out.bytes[0..4], &addr.value.ipv4.address);
        return out;
    }
    var out: IpSocketAddress = .{
        .family = .ipv6,
        .port = addr.value.ipv6.port,
        .flow_info = addr.value.ipv6.flow_info,
        .scope_id = addr.value.ipv6.scope_id,
    };
    for (0..8) |i| std.mem.writeInt(u16, out.bytes[i * 2 ..][0..2], addr.value.ipv6.address[i], .big);
    return out;
}

fn udpWrite(
    sock: *SocketState,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    destination: ?IpSocketAddress,
    out_written: *usize,
) wasi.errno_t {
    out_written.* = 0;
    const bind_err = bindUdpImplicit(sock);
    if (bind_err != .SUCCESS) return bind_err;
    if (sock.pending_error != .SUCCESS) return takeError(&sock.pending_error);
    if (sock.udp_remote) |connected| if (destination) |other| {
        if (!std.meta.eql(connected, other)) return .ISCONN;
    };
    const remote = destination orelse sock.udp_remote;
    if (remote == null) return .DESTADDRREQ;
    const stream_err = ensureUdpStreams(sock, if (sock.udp_remote != null) sock.udp_remote else null);
    if (stream_err != .SUCCESS) return stream_err;

    var total: usize = 0;
    for (0..iovs_len) |i| total = std.math.add(usize, total, iovs[i].len) catch return .INVAL;
    var empty_data: [1]u8 = .{0};
    const allocated = if (total == 0) null else std.heap.wasm_allocator.alloc(u8, total) catch return .NOMEM;
    defer if (allocated) |data| std.heap.wasm_allocator.free(data);
    const data: []u8 = allocated orelse empty_data[0..0];
    var off: usize = 0;
    for (0..iovs_len) |i| {
        @memcpy(data[off..][0..iovs[i].len], iovs[i].base[0..iovs[i].len]);
        off += iovs[i].len;
    }
    const abi_remote = toAbiAddress(remote.?);
    var datagram: AbiOutgoingDatagram = .{
        .data = .{ .ptr = data.ptr, .len = data.len },
        .remote_address = .{
            .is_some = sock.udp_remote == null,
            .value = abi_remote,
        },
    };
    const should_block = !sock.nonblocking and !flags.dontwait;
    while (true) {
        var check: [16]u8 align(8) = @splat(0);
        udp.@"[method]outgoing-datagram-stream.check-send"(sock.udp_out, &check);
        if (check[0] != 0) return socketErrorToErrno(check[8]);
        if (std.mem.readInt(u64, check[8..16], .little) != 0) {
            var ret: [16]u8 align(8) = @splat(0);
            udp.@"[method]outgoing-datagram-stream.send"(sock.udp_out, &datagram, 1, &ret);
            if (ret[0] != 0) return socketErrorToErrno(ret[8]);
            if (std.mem.readInt(u64, ret[8..16], .little) == 1) {
                out_written.* = total;
                return .SUCCESS;
            }
        }
        if (!should_block) return .AGAIN;
        const pollable = udp.@"[method]outgoing-datagram-stream.subscribe"(sock.udp_out);
        if (!waitOwnedPollable(pollable, sock.sndtimeo_ns)) return .AGAIN;
    }
}

fn deliverUdpDatagram(
    data: []const u8,
    source: IpSocketAddress,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_read: *usize,
    out_flags: *SockMsgFlags,
    out_source: ?*IpSocketAddress,
) void {
    if (out_source) |addr| addr.* = source;
    var copied: usize = 0;
    for (0..iovs_len) |i| {
        const take = @min(iovs[i].len, data.len - copied);
        if (take == 0) break;
        @memcpy(iovs[i].base[0..take], data[copied..][0..take]);
        copied += take;
    }
    out_read.* = if (flags.trunc) data.len else copied;
    out_flags.trunc = copied < data.len;
}

fn prefetchUdp(sock: *SocketState) wasi.errno_t {
    if (sock.udp_peek_data != null) return .SUCCESS;
    const stream_err = ensureUdpStreams(sock, sock.udp_remote);
    if (stream_err != .SUCCESS) return stream_err;
    var ret: [12]u8 align(4) = @splat(0);
    udp.@"[method]incoming-datagram-stream.receive"(sock.udp_in, 1, &ret);
    if (ret[0] != 0) return socketErrorToErrno(ret[4]);
    const ptr_addr = std.mem.readInt(usize, ret[4..8], .little);
    const len = std.mem.readInt(usize, ret[8..12], .little);
    if (len == 0) return .AGAIN;
    const datagrams: [*]AbiIncomingDatagram = @ptrFromInt(ptr_addr);
    const datagram = &datagrams[0];
    defer {
        if (datagram.data.len > 0) freeGuestSlice(datagram.data.ptr, datagram.data.len);
        freeGuestSlice(@ptrFromInt(ptr_addr), len * @sizeOf(AbiIncomingDatagram));
    }
    sock.udp_peek_data = std.heap.wasm_allocator.dupe(u8, datagram.data.ptr[0..datagram.data.len]) catch return .NOMEM;
    sock.udp_peek_addr = fromAbiAddress(datagram.remote_address);
    return .SUCCESS;
}

fn udpRead(
    sock: *SocketState,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_read: *usize,
    out_flags: *SockMsgFlags,
    out_source: ?*IpSocketAddress,
) wasi.errno_t {
    out_read.* = 0;
    if (sock.state == .unbound) return .INVAL;
    if (sock.udp_peek_data) |data| {
        deliverUdpDatagram(data, sock.udp_peek_addr.?, iovs, iovs_len, flags, out_read, out_flags, out_source);
        if (!flags.peek) {
            std.heap.wasm_allocator.free(data);
            sock.udp_peek_data = null;
            sock.udp_peek_addr = null;
        }
        return .SUCCESS;
    }
    if (sock.pending_error != .SUCCESS) return takeError(&sock.pending_error);
    const stream_err = ensureUdpStreams(sock, sock.udp_remote);
    if (stream_err != .SUCCESS) return stream_err;
    const should_block = !sock.nonblocking and !flags.dontwait;
    while (true) {
        var ret: [12]u8 align(4) = @splat(0);
        udp.@"[method]incoming-datagram-stream.receive"(sock.udp_in, 1, &ret);
        if (ret[0] != 0) return socketErrorToErrno(ret[4]);
        const ptr_addr = std.mem.readInt(usize, ret[4..8], .little);
        const len = std.mem.readInt(usize, ret[8..12], .little);
        if (len != 0) {
            const datagrams: [*]AbiIncomingDatagram = @ptrFromInt(ptr_addr);
            const datagram = &datagrams[0];
            defer {
                if (datagram.data.len > 0) freeGuestSlice(datagram.data.ptr, datagram.data.len);
                freeGuestSlice(@ptrFromInt(ptr_addr), len * @sizeOf(AbiIncomingDatagram));
            }
            const source = fromAbiAddress(datagram.remote_address);
            if (flags.peek) {
                sock.udp_peek_data = std.heap.wasm_allocator.dupe(u8, datagram.data.ptr[0..datagram.data.len]) catch return .NOMEM;
                sock.udp_peek_addr = source;
                deliverUdpDatagram(sock.udp_peek_data.?, source, iovs, iovs_len, flags, out_read, out_flags, out_source);
            } else {
                deliverUdpDatagram(datagram.data.ptr[0..datagram.data.len], source, iovs, iovs_len, flags, out_read, out_flags, out_source);
            }
            return .SUCCESS;
        }
        if (ptr_addr != 0) freeGuestSlice(@ptrFromInt(ptr_addr), 0);
        if (!should_block) return .AGAIN;
        const pollable = udp.@"[method]incoming-datagram-stream.subscribe"(sock.udp_in);
        if (!waitOwnedPollable(pollable, sock.rcvtimeo_ns)) return .AGAIN;
    }
}

pub fn sockCreate(kind: FdKind, family: IpAddressFamily, nonblocking: bool, out_fd: *wasi.fd_t) wasi.errno_t {
    if (kind == .file) return .INVAL;
    var ret: [8]u8 align(4) = @splat(0);
    if (kind == .tcp_socket)
        tcp.@"create-tcp-socket"(@backingInt(family), &ret)
    else
        udp.@"create-udp-socket"(@backingInt(family), &ret);
    var handle: i32 = -1;
    const err = socketResult8(&ret, &handle);
    if (err != .SUCCESS) return err;
    const sock = std.heap.wasm_allocator.create(SocketState) catch {
        if (kind == .tcp_socket) tcp.@"[resource-drop]tcp-socket"(handle) else udp.@"[resource-drop]udp-socket"(handle);
        return .NOMEM;
    };
    sock.* = .{ .kind = kind, .family = family, .handle = handle, .nonblocking = nonblocking };
    out_fd.* = allocSocketFd(sock) orelse {
        dropSocket(sock);
        return .MFILE;
    };
    return .SUCCESS;
}

pub fn sockBind(fd: wasi.fd_t, addr: IpSocketAddress) wasi.errno_t {
    return bindSocket(getSocket(fd) orelse return notSocketErrno(fd), addr);
}

pub fn sockConnect(fd: wasi.fd_t, addr: IpSocketAddress) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    if (addr.family != sock.family) return .AFNOSUPPORT;
    if (sock.kind == .udp_socket) {
        const bind_err = bindUdpImplicit(sock);
        if (bind_err != .SUCCESS) return bind_err;
        const err = ensureUdpStreams(sock, addr);
        if (err == .SUCCESS) sock.state = .connected;
        return err;
    }
    if (sock.state == .connecting) {
        const err = finishTcpConnect(sock, !sock.nonblocking);
        sock.pending_error = .SUCCESS;
        return if (err == .SUCCESS) .ISCONN else if (err == .INPROGRESS) .ALREADY else err;
    }
    if (sock.state == .connected) return .ISCONN;
    if (sock.state == .closed and sock.pending_error != .SUCCESS) return takeError(&sock.pending_error);
    if (sock.state != .unbound and sock.state != .bound) return .OPNOTSUPP;
    const flat = flatAddress(addr);
    var ret: [2]u8 = @splat(0);
    tcp.@"[method]tcp-socket.start-connect"(
        sock.handle,
        ensureNetwork(),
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
    const start_err = socketResult2(&ret);
    if (start_err != .SUCCESS) return start_err;
    sock.state = .connecting;
    const err = finishTcpConnect(sock, !sock.nonblocking);
    sock.pending_error = .SUCCESS;
    return err;
}

pub fn sockDisconnect(fd: wasi.fd_t) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    if (sock.kind != .udp_socket) return .AFNOSUPPORT;
    if (sock.udp_peek_data) |data| std.heap.wasm_allocator.free(data);
    sock.udp_peek_data = null;
    sock.udp_peek_addr = null;
    if (sock.udp_in >= 0) udp.@"[resource-drop]incoming-datagram-stream"(sock.udp_in);
    if (sock.udp_out >= 0) udp.@"[resource-drop]outgoing-datagram-stream"(sock.udp_out);
    sock.udp_in = -1;
    sock.udp_out = -1;
    sock.udp_remote = null;
    sock.state = .bound;
    return .SUCCESS;
}

pub fn sockListen(fd: wasi.fd_t, backlog: u64) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    if (sock.kind != .tcp_socket) return .OPNOTSUPP;
    if (sock.state == .listening) return .SUCCESS;
    if (sock.state == .unbound) {
        const bind_err = bindSocket(sock, .{ .family = sock.family });
        if (bind_err != .SUCCESS) return bind_err;
    }
    if (sock.state != .bound) return .DESTADDRREQ;
    var ret: [2]u8 = @splat(0);
    tcp.@"[method]tcp-socket.set-listen-backlog-size"(sock.handle, backlog, &ret);
    const backlog_err = socketResult2(&ret);
    if (backlog_err != .SUCCESS) return backlog_err;
    ret = @splat(0);
    tcp.@"[method]tcp-socket.start-listen"(sock.handle, &ret);
    const start_err = socketResult2(&ret);
    if (start_err != .SUCCESS) return start_err;
    const err = finishSocketOperation(sock, tcp.@"[method]tcp-socket.finish-listen", 0);
    if (err == .SUCCESS) sock.state = .listening;
    return err;
}

pub fn sockAcceptAddr(fd: wasi.fd_t, flags: wasi.fdflags_t, out_fd: *wasi.fd_t, out_addr: ?*IpSocketAddress) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    if (sock.kind != .tcp_socket) return .OPNOTSUPP;
    if (sock.state != .listening) return .INVAL;
    while (true) {
        var ret: [16]u8 align(4) = @splat(0);
        tcp.@"[method]tcp-socket.accept"(sock.handle, &ret);
        if (ret[0] == 0) {
            const child = std.heap.wasm_allocator.create(SocketState) catch {
                @"[resource-drop]input-stream"(std.mem.readInt(i32, ret[8..12], .little));
                @"[resource-drop]output-stream"(std.mem.readInt(i32, ret[12..16], .little));
                tcp.@"[resource-drop]tcp-socket"(std.mem.readInt(i32, ret[4..8], .little));
                return .NOMEM;
            };
            child.* = .{
                .kind = .tcp_socket,
                .family = sock.family,
                .handle = std.mem.readInt(i32, ret[4..8], .little),
                .state = .connected,
                .nonblocking = flags.NONBLOCK,
                .input = std.mem.readInt(i32, ret[8..12], .little),
                .output = std.mem.readInt(i32, ret[12..16], .little),
            };
            out_fd.* = allocSocketFd(child) orelse {
                dropSocket(child);
                return .MFILE;
            };
            if (out_addr) |addr| {
                const addr_err = sockGetRemoteAddr(out_fd.*, addr);
                if (addr_err != .SUCCESS) {
                    _ = socketClose(out_fd.*);
                    return addr_err;
                }
            }
            return .SUCCESS;
        }
        const err = socketErrorToErrno(ret[4]);
        if (err != .AGAIN) return err;
        if (sock.nonblocking) return .AGAIN;
        if (!waitSocket(sock, sock.rcvtimeo_ns)) return .AGAIN;
    }
}

pub fn sockSendTo(
    fd: wasi.fd_t,
    iovs: [*]const wasi.ciovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    dest_addr: ?IpSocketAddress,
    out_written: *usize,
) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    return if (sock.kind == .tcp_socket)
        tcpWrite(sock, iovs, iovs_len, flags, out_written)
    else
        udpWrite(sock, iovs, iovs_len, flags, dest_addr, out_written);
}

pub fn sockRecvFrom(
    fd: wasi.fd_t,
    iovs: [*]const wasi.iovec_t,
    iovs_len: usize,
    flags: SockMsgFlags,
    out_read: *usize,
    out_flags: *SockMsgFlags,
    out_source: ?*IpSocketAddress,
) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    return if (sock.kind == .tcp_socket)
        tcpRead(sock, iovs, iovs_len, flags, out_read)
    else
        udpRead(sock, iovs, iovs_len, flags, out_read, out_flags, out_source);
}

pub fn sockShutdown(fd: wasi.fd_t, how: wasi.sdflags_t) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    if (sock.kind == .udp_socket) return .OPNOTSUPP;
    if (sock.state == .connecting) _ = finishTcpConnect(sock, false);
    if (sock.state != .connected) return .NOTCONN;
    const shutdown_type: i32 = if (how.RD and how.WR) 2 else if (how.RD) 0 else if (how.WR) 1 else return .INVAL;
    var ret: [2]u8 = @splat(0);
    tcp.@"[method]tcp-socket.shutdown"(sock.handle, shutdown_type, &ret);
    const err = socketResult2(&ret);
    if (err == .SUCCESS) {
        if (how.RD) sock.rd_eof = true;
        if (how.WR) sock.wr_closed = true;
    }
    return err;
}

fn getSocketAddress(sock: *SocketState, remote: bool, out_addr: *IpSocketAddress) wasi.errno_t {
    if (remote and sock.kind == .udp_socket and sock.udp_remote == null) return .NOTCONN;
    var ret: [36]u8 align(4) = @splat(0);
    if (sock.kind == .tcp_socket) {
        if (remote)
            tcp.@"[method]tcp-socket.remote-address"(sock.handle, &ret)
        else
            tcp.@"[method]tcp-socket.local-address"(sock.handle, &ret);
    } else {
        if (remote)
            udp.@"[method]udp-socket.remote-address"(sock.handle, &ret)
        else
            udp.@"[method]udp-socket.local-address"(sock.handle, &ret);
    }
    if (ret[0] != 0) {
        const err = socketErrorToErrno(ret[4]);
        if (!remote and err == .INVAL and sock.state == .unbound) {
            out_addr.* = .{ .family = sock.family };
            return .SUCCESS;
        }
        return if (remote and err == .INVAL) .NOTCONN else err;
    }
    out_addr.* = decodeSocketAddress(&ret);
    return .SUCCESS;
}

pub fn sockGetLocalAddr(fd: wasi.fd_t, out_addr: *IpSocketAddress) wasi.errno_t {
    return getSocketAddress(getSocket(fd) orelse return notSocketErrno(fd), false, out_addr);
}

pub fn sockGetRemoteAddr(fd: wasi.fd_t, out_addr: *IpSocketAddress) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    if (sock.kind == .tcp_socket and sock.state == .connecting) _ = finishTcpConnect(sock, false);
    return getSocketAddress(sock, true, out_addr);
}

pub fn sockGetFamily(fd: wasi.fd_t, out_family: *IpAddressFamily) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    out_family.* = sock.family;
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

fn getSocketOptResult(sock: *SocketState, opt: SockOpt, out_val: *u64) wasi.errno_t {
    var ret16: [16]u8 align(8) = @splat(0);
    var ret8: [8]u8 align(4) = @splat(0);
    var ret2: [2]u8 = @splat(0);
    switch (opt) {
        .so_keepalive => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            tcp.@"[method]tcp-socket.keep-alive-enabled"(sock.handle, &ret2);
            if (ret2[0] != 0) return socketErrorToErrno(ret2[1]);
            out_val.* = ret2[1];
        },
        .so_rcvbuf => {
            if (sock.kind == .tcp_socket)
                tcp.@"[method]tcp-socket.receive-buffer-size"(sock.handle, &ret16)
            else
                udp.@"[method]udp-socket.receive-buffer-size"(sock.handle, &ret16);
            if (ret16[0] != 0) return socketErrorToErrno(ret16[8]);
            out_val.* = std.mem.readInt(u64, ret16[8..16], .little);
        },
        .so_sndbuf => {
            if (sock.kind == .tcp_socket)
                tcp.@"[method]tcp-socket.send-buffer-size"(sock.handle, &ret16)
            else
                udp.@"[method]udp-socket.send-buffer-size"(sock.handle, &ret16);
            if (ret16[0] != 0) return socketErrorToErrno(ret16[8]);
            out_val.* = std.mem.readInt(u64, ret16[8..16], .little);
        },
        .tcp_keepidle_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            tcp.@"[method]tcp-socket.keep-alive-idle-time"(sock.handle, &ret16);
            if (ret16[0] != 0) return socketErrorToErrno(ret16[8]);
            out_val.* = std.mem.readInt(u64, ret16[8..16], .little);
        },
        .tcp_keepintvl_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            tcp.@"[method]tcp-socket.keep-alive-interval"(sock.handle, &ret16);
            if (ret16[0] != 0) return socketErrorToErrno(ret16[8]);
            out_val.* = std.mem.readInt(u64, ret16[8..16], .little);
        },
        .tcp_keepcnt => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            tcp.@"[method]tcp-socket.keep-alive-count"(sock.handle, &ret8);
            if (ret8[0] != 0) return socketErrorToErrno(ret8[4]);
            out_val.* = std.mem.readInt(u32, ret8[4..8], .little);
        },
        .ip_hop_limit => {
            if (sock.kind == .tcp_socket)
                tcp.@"[method]tcp-socket.hop-limit"(sock.handle, &ret2)
            else
                udp.@"[method]udp-socket.unicast-hop-limit"(sock.handle, &ret2);
            if (ret2[0] != 0) return socketErrorToErrno(ret2[1]);
            out_val.* = ret2[1];
        },
        else => unreachable,
    }
    return .SUCCESS;
}

pub fn sockGetOptU64(fd: wasi.fd_t, opt: SockOpt, out_val: *u64) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    switch (opt) {
        .so_type => out_val.* = if (sock.kind == .tcp_socket) @backingInt(wasi.filetype_t.SOCKET_STREAM) else @backingInt(wasi.filetype_t.SOCKET_DGRAM),
        .so_domain => out_val.* = if (sock.family == .ipv4) 1 else 2,
        .so_protocol => out_val.* = if (sock.kind == .tcp_socket) 6 else 17,
        .so_acceptconn => out_val.* = @intFromBool(sock.state == .listening),
        .so_error => {
            if (sock.kind == .tcp_socket and sock.state == .connecting) _ = finishTcpConnect(sock, false);
            const err = for ([_]*wasi.errno_t{ &sock.pending_error, &sock.recv_error, &sock.send_error }) |err| {
                if (err.* != .SUCCESS) break takeError(err);
            } else .SUCCESS;
            out_val.* = @backingInt(err);
        },
        .so_reuseaddr => out_val.* = @intFromBool(sock.reuseaddr),
        .so_rcvtimeo_ns => out_val.* = sock.rcvtimeo_ns,
        .so_sndtimeo_ns => out_val.* = sock.sndtimeo_ns,
        .tcp_nodelay => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            out_val.* = @intFromBool(sock.nodelay);
        },
        .ipv6_v6only => {
            if (sock.family != .ipv6) return .NOPROTOOPT;
            out_val.* = 1;
        },
        else => return getSocketOptResult(sock, opt, out_val),
    }
    return .SUCCESS;
}

fn setSocketOptResult(sock: *SocketState, opt: SockOpt, val: u64) wasi.errno_t {
    var ret: [2]u8 = @splat(0);
    switch (opt) {
        .so_keepalive => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            tcp.@"[method]tcp-socket.set-keep-alive-enabled"(sock.handle, @intFromBool(val != 0), &ret);
        },
        .so_rcvbuf => {
            if (val == 0) return .INVAL;
            if (sock.kind == .tcp_socket)
                tcp.@"[method]tcp-socket.set-receive-buffer-size"(sock.handle, val, &ret)
            else
                udp.@"[method]udp-socket.set-receive-buffer-size"(sock.handle, val, &ret);
        },
        .so_sndbuf => {
            if (val == 0) return .INVAL;
            if (sock.kind == .tcp_socket)
                tcp.@"[method]tcp-socket.set-send-buffer-size"(sock.handle, val, &ret)
            else
                udp.@"[method]udp-socket.set-send-buffer-size"(sock.handle, val, &ret);
        },
        .tcp_keepidle_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            if (val == 0) return .INVAL;
            tcp.@"[method]tcp-socket.set-keep-alive-idle-time"(sock.handle, val, &ret);
        },
        .tcp_keepintvl_ns => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            if (val == 0) return .INVAL;
            tcp.@"[method]tcp-socket.set-keep-alive-interval"(sock.handle, val, &ret);
        },
        .tcp_keepcnt => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            if (val == 0 or val > std.math.maxInt(u32)) return .INVAL;
            tcp.@"[method]tcp-socket.set-keep-alive-count"(sock.handle, @intCast(val), &ret);
        },
        .ip_hop_limit => {
            if (val == 0 or val > 255) return .INVAL;
            if (sock.kind == .tcp_socket)
                tcp.@"[method]tcp-socket.set-hop-limit"(sock.handle, @intCast(val), &ret)
            else
                udp.@"[method]udp-socket.set-unicast-hop-limit"(sock.handle, @intCast(val), &ret);
        },
        else => unreachable,
    }
    return socketResult2(&ret);
}

pub fn sockSetOptU64(fd: wasi.fd_t, opt: SockOpt, val: u64) wasi.errno_t {
    const sock = getSocket(fd) orelse return notSocketErrno(fd);
    switch (opt) {
        .so_reuseaddr => sock.reuseaddr = val != 0,
        .so_rcvtimeo_ns => sock.rcvtimeo_ns = val,
        .so_sndtimeo_ns => sock.sndtimeo_ns = val,
        .tcp_nodelay => {
            if (sock.kind != .tcp_socket) return .NOPROTOOPT;
            sock.nodelay = val != 0;
        },
        .ipv6_v6only => {
            if (sock.family != .ipv6) return .NOPROTOOPT;
            if (val == 0) return .OPNOTSUPP;
        },
        .so_type, .so_domain, .so_protocol, .so_acceptconn, .so_error => return .NOPROTOOPT,
        else => return setSocketOptResult(sock, opt, val),
    }
    return .SUCCESS;
}

pub fn resolveAddressesFiltered(
    name: []const u8,
    filter: ?IpAddressFamily,
    out: []IpAddress,
    out_count: *usize,
) LookupError {
    out_count.* = 0;
    var ret: [8]u8 align(4) = @splat(0);
    var empty_name: [1]u8 = .{0};
    ip_name_lookup.@"resolve-addresses"(ensureNetwork(), if (name.len == 0) empty_name[0..].ptr else name.ptr, name.len, &ret);
    if (ret[0] != 0) return switch (ret[4]) {
        1 => .access_denied,
        3 => .invalid_argument,
        18 => .name_unresolvable,
        19 => .temporary_resolver_failure,
        20 => .permanent_resolver_failure,
        else => .other,
    };
    const stream = std.mem.readInt(i32, ret[4..8], .little);
    defer ip_name_lookup.@"[resource-drop]resolve-address-stream"(stream);
    while (out_count.* < out.len) {
        var next: [22]u8 align(2) = @splat(0);
        ip_name_lookup.@"[method]resolve-address-stream.resolve-next-address"(stream, &next);
        if (next[0] != 0) {
            if (next[2] == 8) {
                const pollable = ip_name_lookup.@"[method]resolve-address-stream.subscribe"(stream);
                _ = waitOwnedPollable(pollable, 0);
                continue;
            }
            return switch (next[2]) {
                1 => .access_denied,
                3 => .invalid_argument,
                18 => .name_unresolvable,
                19 => .temporary_resolver_failure,
                20 => .permanent_resolver_failure,
                else => .other,
            };
        }
        if (next[2] == 0) break;
        const family: IpAddressFamily = if (next[4] == 0) .ipv4 else .ipv6;
        if (filter == null or filter.? == family) {
            var addr: IpAddress = .{ .family = family };
            if (family == .ipv4) {
                @memcpy(addr.bytes[0..4], next[6..10]);
            } else {
                for (0..8) |i| {
                    std.mem.writeInt(u16, addr.bytes[i * 2 ..][0..2], std.mem.readInt(u16, next[6 + i * 2 ..][0..2], .little), .big);
                }
            }
            out[out_count.*] = addr;
            out_count.* += 1;
        }
    }
    return .success;
}

pub fn socketClose(fd: wasi.fd_t) wasi.errno_t {
    const sock = removeSocket(fd) orelse return .BADF;
    dropSocket(sock);
    return .SUCCESS;
}

pub fn isSocketFd(fd: wasi.fd_t) bool {
    return getSocket(fd) != null;
}

const POLLIN: i16 = 0x1;
const POLLOUT: i16 = 0x2;
const POLLERR: i16 = 0x1000;
const POLLHUP: i16 = 0x2000;

/// The result of `poll` for a socket, without waiting. Data and errors that this takes from the
/// host stay in `sock` for the calls that read them.
pub fn socketPollNow(fd: wasi.fd_t, events: i16) i16 {
    const sock = getSocket(fd).?;
    if (sock.kind == .udp_socket) return udpPollNow(sock, events);
    if (sock.state == .connecting) _ = finishTcpConnect(sock, false);
    switch (sock.state) {
        .connecting => return 0,
        .listening => return if (events & POLLIN != 0 and socketIsReady(sock)) POLLIN else 0,
        .unbound, .bound => return (events & POLLOUT) | POLLHUP,
        .closed => {
            const err: i16 = if (sock.pending_error != .SUCCESS) POLLERR else 0;
            return (events & (POLLIN | POLLOUT)) | POLLHUP | err;
        },
        .connected => {},
    }

    var revents: i16 = 0;
    if (events & POLLIN != 0) {
        if (sock.peek_data == null) prefetchTcp(sock) catch return POLLERR;
        if (sock.peek_data != null or sock.rd_eof) revents |= POLLIN;
    }
    if (events & POLLOUT != 0) {
        if (sock.wr_closed) {
            revents |= POLLOUT;
        } else if (checkTcpWrite(sock)) |permit| {
            if (permit != 0) revents |= POLLOUT;
        } else {
            revents |= POLLOUT | POLLERR | POLLHUP;
        }
    }
    if (sock.recv_error != .SUCCESS or sock.send_error != .SUCCESS) revents |= POLLERR;
    if (sock.rd_eof and (sock.wr_closed or sock.recv_error != .SUCCESS)) revents |= POLLHUP;
    return revents;
}

fn udpPollNow(sock: *SocketState, events: i16) i16 {
    if (sock.state == .unbound) return events & POLLOUT;
    var revents: i16 = 0;
    if (events & POLLIN != 0 and sock.pending_error == .SUCCESS) switch (prefetchUdp(sock)) {
        .SUCCESS => revents |= POLLIN,
        .AGAIN => {},
        else => |err| sock.pending_error = err,
    };
    if (events & POLLOUT != 0 and sock.pending_error == .SUCCESS) {
        const stream_err = ensureUdpStreams(sock, sock.udp_remote);
        if (stream_err == .SUCCESS) {
            var check: [16]u8 align(8) = @splat(0);
            udp.@"[method]outgoing-datagram-stream.check-send"(sock.udp_out, &check);
            if (check[0] != 0)
                sock.pending_error = socketErrorToErrno(check[8])
            else if (std.mem.readInt(u64, check[8..16], .little) != 0)
                revents |= POLLOUT;
        } else sock.pending_error = stream_err;
    }
    if (sock.pending_error != .SUCCESS) revents |= (events & (POLLIN | POLLOUT)) | POLLERR;
    return revents;
}

fn socketIsReady(sock: *SocketState) bool {
    const pollable = tcp.@"[method]tcp-socket.subscribe"(sock.handle);
    defer @"[resource-drop]pollable"(pollable);
    return @"[method]pollable.ready"(pollable) != 0;
}

/// The number of bytes that can be read without waiting, for `FIONREAD`.
pub fn socketBytesAvailable(fd: wasi.fd_t, out: *usize) wasi.errno_t {
    const sock = getSocket(fd).?;
    out.* = 0;
    if (sock.kind == .udp_socket) {
        if (sock.state == .unbound or sock.pending_error != .SUCCESS) return .SUCCESS;
        switch (prefetchUdp(sock)) {
            .SUCCESS => out.* = sock.udp_peek_data.?.len,
            .AGAIN => {},
            else => |err| sock.pending_error = err,
        }
        return .SUCCESS;
    }
    if (sock.state == .listening) return .INVAL;
    if (sock.state != .connected) return .SUCCESS;
    prefetchTcp(sock) catch return .NOMEM;
    if (sock.peek_data) |data| out.* = data.len - sock.peek_offset;
    return .SUCCESS;
}

/// The pollable that becomes ready when `socketPollNow` should look at the socket again for one
/// of `POLLIN` and `POLLOUT`, or null if nothing can change.
pub fn socketPollable(fd: wasi.fd_t, event: i16) ?i32 {
    const sock = getSocket(fd).?;
    if (sock.kind == .udp_socket) {
        if (event == 0 or sock.udp_in < 0) return null;
        return if (event == POLLIN)
            udp.@"[method]incoming-datagram-stream.subscribe"(sock.udp_in)
        else
            udp.@"[method]outgoing-datagram-stream.subscribe"(sock.udp_out);
    }
    return switch (sock.state) {
        .connecting => tcp.@"[method]tcp-socket.subscribe"(sock.handle),
        .listening => if (event == POLLIN) tcp.@"[method]tcp-socket.subscribe"(sock.handle) else null,
        .connected => switch (event) {
            POLLIN => @"[method]input-stream.subscribe"(sock.input),
            POLLOUT => @"[method]output-stream.subscribe"(sock.output),
            else => null,
        },
        .unbound, .bound, .closed => null,
    };
}

/// Whether standard input has data or is at its end.
pub fn stdinReady() bool {
    const pollable = @"[method]input-stream.subscribe"(getStdinHandle());
    defer @"[resource-drop]pollable"(pollable);
    return @"[method]pollable.ready"(pollable) != 0;
}

/// Waits until standard input or a socket in `fds` may be ready, or until the timeout. Returns whether
/// the time is over. `handles` needs space for two handles for each descriptor, and one more.
pub fn waitPollables(ops: ?*const SocketOps, fds: []const SocketPollFd, handles: [*]i32, timeout_ms: c_int) bool {
    var count: usize = 0;
    for (fds) |fd| {
        const wanted = fd.events & (POLLIN | POLLOUT);
        if (ops != null and ops.?.is_socket(fd.fd)) {
            for (if (wanted == 0) &[_]i16{0} else &[_]i16{ POLLIN, POLLOUT }) |event| {
                if (wanted & event != event) continue;
                const handle = ops.?.pollable(fd.fd, event);
                if (handle < 0) continue;
                handles[count] = handle;
                count += 1;
            }
        } else if (fd.fd == 0 and wanted & POLLIN != 0) {
            handles[count] = @"[method]input-stream.subscribe"(getStdinHandle());
            count += 1;
        }
    }
    if (timeout_ms >= 0) {
        handles[count] = @"subscribe-duration"(@as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms);
        count += 1;
    } else if (count == 0) {
        // Nothing that is waited for can happen, but the host does not accept an empty list.
        handles[count] = @"subscribe-duration"(std.time.ns_per_hour);
        count += 1;
    }
    defer for (handles[0..count]) |handle| @"[resource-drop]pollable"(handle);

    var ready_ret: [8]u8 align(4) = @splat(0);
    poll(handles, count, &ready_ret);
    const ready_ptr_addr = std.mem.readInt(usize, ready_ret[0..4], .little);
    const ready_len = std.mem.readInt(usize, ready_ret[4..8], .little);
    defer if (ready_len > 0) freeGuestSlice(@ptrFromInt(ready_ptr_addr), ready_len * @sizeOf(u32));
    const ready_indices: [*]const u32 = @ptrFromInt(ready_ptr_addr);
    // The timer is the last one.
    return timeout_ms >= 0 and
        std.mem.findScalar(u32, ready_indices[0..ready_len], @intCast(count - 1)) != null;
}

pub fn poll_oneoff(
    in: *const wasi.subscription_t,
    out: *wasi.event_t,
    nsubscriptions: usize,
    nevents: *usize,
) callconv(.c) wasi.errno_t {
    nevents.* = 0;
    if (nsubscriptions == 0) return .SUCCESS;

    const subs: [*]const wasi.subscription_t = @ptrCast(in);
    const events: [*]wasi.event_t = @ptrCast(out);

    var out_idx: usize = 0;
    for (0..nsubscriptions) |i| {
        const sub = subs[i];
        switch (sub.u.tag) {
            .CLOCK => {
                events[out_idx] = .{
                    .userdata = sub.userdata,
                    .@"error" = waitClock(sub.u.u.clock),
                    .type = .CLOCK,
                    .fd_readwrite = .{
                        .nbytes = 0,
                        .flags = 0,
                    },
                };
                out_idx += 1;
            },
            .FD_READ, .FD_WRITE => {
                events[out_idx] = .{
                    .userdata = sub.userdata,
                    .@"error" = .OPNOTSUPP,
                    .type = sub.u.tag,
                    .fd_readwrite = .{
                        .nbytes = 0,
                        .flags = 0,
                    },
                };
                out_idx += 1;
            },
        }
    }

    nevents.* = out_idx;
    return .SUCCESS;
}

pub fn proc_exit(rval: wasi.exitcode_t) callconv(.c) noreturn {
    exit(if (rval == 0) 0 else 1);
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
    return .SUCCESS;
}

pub fn sock_accept(sock: wasi.fd_t, flags: wasi.fdflags_t, fd: *wasi.fd_t) callconv(.c) wasi.errno_t {
    return sockAcceptAddr(sock, flags, fd, null);
}

pub fn sock_recv(
    sock: wasi.fd_t,
    ri_data: [*]wasi.iovec_t,
    ri_data_len: usize,
    ri_flags: wasi.riflags_t,
    ro_datalen: *usize,
    ro_flags: *wasi.roflags_t,
) callconv(.c) wasi.errno_t {
    var flags: SockMsgFlags = .{
        .peek = (ri_flags & wasi.SOCK.RECV_PEEK) != 0,
        .waitall = (ri_flags & wasi.SOCK.RECV_WAITALL) != 0,
    };
    const err = sockRecvFrom(sock, ri_data, ri_data_len, flags, ro_datalen, &flags, null);
    ro_flags.* = if (flags.trunc) wasi.SOCK.RECV_DATA_TRUNCATED else 0;
    return err;
}

pub fn sock_send(
    sock: wasi.fd_t,
    si_data: [*]const wasi.ciovec_t,
    si_data_len: usize,
    si_flags: wasi.siflags_t,
    so_datalen: *usize,
) callconv(.c) wasi.errno_t {
    _ = si_flags;
    return sockSendTo(sock, si_data, si_data_len, .{}, null, so_datalen);
}

pub fn sock_shutdown(sock: wasi.fd_t, how: wasi.sdflags_t) callconv(.c) wasi.errno_t {
    return sockShutdown(sock, how);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "errorCodeToErrno mapping" {
    try std.testing.expectEqual(wasi.errno_t.ACCES, errorCodeToErrno(0));
    try std.testing.expectEqual(wasi.errno_t.AGAIN, errorCodeToErrno(1));
    try std.testing.expectEqual(wasi.errno_t.BADF, errorCodeToErrno(3));
    try std.testing.expectEqual(wasi.errno_t.EXIST, errorCodeToErrno(7));
    try std.testing.expectEqual(wasi.errno_t.INVAL, errorCodeToErrno(12));
    try std.testing.expectEqual(wasi.errno_t.IO, errorCodeToErrno(13));
    try std.testing.expectEqual(wasi.errno_t.ISDIR, errorCodeToErrno(14));
    try std.testing.expectEqual(wasi.errno_t.NOENT, errorCodeToErrno(20));
    try std.testing.expectEqual(wasi.errno_t.NOTDIR, errorCodeToErrno(24));
    try std.testing.expectEqual(wasi.errno_t.NOTEMPTY, errorCodeToErrno(25));
    try std.testing.expectEqual(wasi.errno_t.OPNOTSUPP, errorCodeToErrno(27));
    try std.testing.expectEqual(wasi.errno_t.PERM, errorCodeToErrno(31));
    try std.testing.expectEqual(wasi.errno_t.PIPE, errorCodeToErrno(32));
    try std.testing.expectEqual(wasi.errno_t.ROFS, errorCodeToErrno(33));
    try std.testing.expectEqual(wasi.errno_t.SPIPE, errorCodeToErrno(34));
    try std.testing.expectEqual(wasi.errno_t.XDEV, errorCodeToErrno(36));
    try std.testing.expectEqual(wasi.errno_t.IO, errorCodeToErrno(99));
}

test "descriptorTypeToFiletype mapping" {
    try std.testing.expectEqual(wasi.filetype_t.UNKNOWN, descriptorTypeToFiletype(0));
    try std.testing.expectEqual(wasi.filetype_t.BLOCK_DEVICE, descriptorTypeToFiletype(1));
    try std.testing.expectEqual(wasi.filetype_t.CHARACTER_DEVICE, descriptorTypeToFiletype(2));
    try std.testing.expectEqual(wasi.filetype_t.DIRECTORY, descriptorTypeToFiletype(3));
    try std.testing.expectEqual(wasi.filetype_t.SYMBOLIC_LINK, descriptorTypeToFiletype(5));
    try std.testing.expectEqual(wasi.filetype_t.REGULAR_FILE, descriptorTypeToFiletype(6));
    try std.testing.expectEqual(wasi.filetype_t.SOCKET_STREAM, descriptorTypeToFiletype(7));
}

test "flag translations" {
    try std.testing.expectEqual(@as(u32, 0), translateLookupFlags(.{}));
    try std.testing.expectEqual(@as(u32, 1), translateLookupFlags(.{ .SYMLINK_FOLLOW = true }));

    try std.testing.expectEqual(@as(u32, 0b1111), translateOpenFlags(.{
        .CREAT = true,
        .DIRECTORY = true,
        .EXCL = true,
        .TRUNC = true,
    }));

    try std.testing.expectEqual(@as(u32, 1), translateDescriptorFlags(.{}, .{}, .{}));
    try std.testing.expectEqual(@as(u32, 3), translateDescriptorFlags(.{ .FD_READ = true, .FD_WRITE = true }, .{}, .{}));
    try std.testing.expectEqual(@as(u32, 2 | 4 | 8 | 16), translateDescriptorFlags(
        .{ .FD_WRITE = true },
        .{},
        .{ .SYNC = true, .DSYNC = true, .RSYNC = true },
    ));
    try std.testing.expectEqual(@as(u32, 1 | 32), translateDescriptorFlags(
        .{ .FD_READDIR = true, .PATH_CREATE_FILE = true },
        .{ .DIRECTORY = true },
        .{},
    ));
}

test "writeFilestatFromDescriptorStat layout" {
    var raw: [104]u8 align(8) = @splat(0);
    raw[0] = 0; // ok
    raw[8] = 6; // regular-file
    std.mem.writeInt(u64, raw[16..24], 2, .little); // link-count
    std.mem.writeInt(u64, raw[24..32], 4096, .little); // size
    raw[32] = 1; // atim some
    std.mem.writeInt(u64, raw[40..48], 10, .little);
    std.mem.writeInt(u32, raw[48..52], 500, .little);
    raw[56] = 1; // mtim some
    std.mem.writeInt(u64, raw[64..72], 20, .little);
    std.mem.writeInt(u32, raw[72..76], 250, .little);
    raw[80] = 0; // ctim none

    var st: wasi.filestat_t = undefined;
    writeFilestatFromDescriptorStat(&raw, &st);
    try std.testing.expectEqual(wasi.filetype_t.REGULAR_FILE, st.filetype);
    try std.testing.expectEqual(@as(u64, 2), st.nlink);
    try std.testing.expectEqual(@as(u64, 4096), st.size);
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_s + 500), st.atim);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_s + 250), st.mtim);
    try std.testing.expectEqual(@as(u64, 0), st.ctim);
}

test "canonical ABI struct layouts and timestamp decoding" {
    if (@sizeOf(usize) == 4) {
        try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonString));
        try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonStringList));
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(CanonEnvPair));
        try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonEnvList));
        try std.testing.expectEqual(@as(usize, 12), @sizeOf(CanonPreopenEntry));
        try std.testing.expectEqual(@as(usize, 8), @sizeOf(CanonPreopenList));
    }
    // Not on x86, where the alignment of `u64` is 4.
    if (@alignOf(u64) == 8) {
        try std.testing.expectEqual(@as(usize, 16), @sizeOf(CanonDatetime));
        try std.testing.expectEqual(@as(usize, 8), @alignOf(CanonDatetime));
    }

    try std.testing.expect(decodeFstTimestamps(0, 0, .{ .ATIM = true, .ATIM_NOW = true }) == null);
    try std.testing.expect(decodeFstTimestamps(0, 0, .{ .MTIM = true, .MTIM_NOW = true }) == null);

    const decoded = decodeFstTimestamps(
        3 * std.time.ns_per_s + 42,
        0,
        .{ .ATIM = true, .MTIM_NOW = true },
    ).?;
    try std.testing.expectEqual(@as(i32, 2), decoded.atim.tag);
    try std.testing.expectEqual(@as(u64, 3), decoded.atim.sec);
    try std.testing.expectEqual(@as(u32, 42), decoded.atim.nsec);
    try std.testing.expectEqual(@as(i32, 1), decoded.mtim.tag);

    var ok_ret: [8]u8 align(4) = @splat(0);
    try std.testing.expectEqual(wasi.errno_t.SUCCESS, descriptorErrorOnlyResult(&ok_ret));

    var err_ret_canon: [8]u8 align(4) = @splat(0);
    err_ret_canon[0] = 1;
    err_ret_canon[1] = 20; // no-entry at offset 1
    try std.testing.expectEqual(wasi.errno_t.NOENT, descriptorErrorOnlyResult(&err_ret_canon));

    if (builtin.os.tag == .wasip2) {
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

    const saved_init = preopens_initialized;
    const saved_count = preopens_count;
    const saved_fd3 = fd_table[3];
    const saved_fd4 = fd_table[4];
    defer {
        preopens_initialized = saved_init;
        preopens_count = saved_count;
        fd_table[3] = saved_fd3;
        fd_table[4] = saved_fd4;
    }

    preopens_initialized = true;
    preopens_count = 2;
    fd_table[3] = .{
        .in_use = true,
        .is_preopen = true,
        .handle = 10,
        .preopen_name_ptr = ".",
        .preopen_name_len = 1,
    };
    fd_table[4] = .{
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

test "FdEntry stream caching and invalidation" {
    if (builtin.os.tag.isWasi()) return error.SkipZigTest;

    const saved_init = preopens_initialized;
    const saved_fd5 = fd_table[5];
    const saved_fd6 = fd_table[6];
    defer {
        preopens_initialized = saved_init;
        fd_table[5] = saved_fd5;
        fd_table[6] = saved_fd6;
    }

    preopens_initialized = true;
    fd_table[5] = .{
        .in_use = true,
        .handle = 50,
        .position = 128,
        .read_stream = 101,
        .read_stream_offset = 128,
        .write_stream = 102,
        .write_stream_offset = 128,
    };
    fd_table[6] = .{
        .in_use = true,
        .handle = 60,
        .position = 64,
        .read_stream = 201,
        .read_stream_offset = 64,
    };

    // Writing to fd 5 invalidates fd 5's read stream, but preserves fd 6's read stream.
    invalidateReadStreamsForEntry(&fd_table[5]);
    try std.testing.expectEqual(@as(i32, -1), fd_table[5].read_stream);
    try std.testing.expectEqual(@as(u64, 0), fd_table[5].read_stream_offset);
    try std.testing.expectEqual(@as(i32, 102), fd_table[5].write_stream);
    try std.testing.expectEqual(@as(i32, 201), fd_table[6].read_stream);

    // Seeking to the current position preserves cached streams.
    var newoffset: wasi.filesize_t = 0;
    try std.testing.expectEqual(wasi.errno_t.SUCCESS, fd_seek(6, 0, .CUR, &newoffset));
    try std.testing.expectEqual(@as(wasi.filesize_t, 64), newoffset);
    try std.testing.expectEqual(@as(i32, 201), fd_table[6].read_stream);

    // Seeking to a different position invalidates cached streams.
    try std.testing.expectEqual(wasi.errno_t.SUCCESS, fd_seek(6, 16, .CUR, &newoffset));
    try std.testing.expectEqual(@as(wasi.filesize_t, 80), newoffset);
    try std.testing.expectEqual(@as(i32, -1), fd_table[6].read_stream);

    try std.testing.expectEqual(wasi.errno_t.SUCCESS, fd_fdstat_set_flags(5, .{ .APPEND = true }));
    try std.testing.expect(fd_table[5].append);
    try std.testing.expectEqual(@as(i32, -1), fd_table[5].write_stream);
    try std.testing.expectEqual(@as(u64, 0), fd_table[5].write_stream_offset);
}
