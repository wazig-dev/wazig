//! POSIX socket and DNS (`sys/socket.h`, `netdb.h`) implementation for WASI Preview 2
//! and Preview 3, backed by the matching `std.os.wasi` socket layer.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../c.zig").symbol;
const wasi = std.os.wasi;
const net = if (builtin.os.tag == .wasip2) wasi.p2 else wasi.p3;
const p2_socket_ops = if (builtin.os.tag == .wasip2) @import("wasi_p2_sockets.zig") else struct {
    fn install() void {}
    fn configure(_: wasi.fd_t) void {}
};

comptime {
    if (builtin.os.tag != .wasip2 and builtin.os.tag != .wasip3) {
        @compileError("wasi_sockets.zig is only for wasip2 and wasip3");
    }
}

const c_malloc = @extern(*const fn (usize) callconv(.c) ?[*]align(@alignOf(usize)) u8, .{ .name = "malloc" });
const c_free = @extern(*const fn (?*anyopaque) callconv(.c) void, .{ .name = "free" });
const c_inet_pton = @extern(*const fn (c_int, [*:0]const u8, *anyopaque) callconv(.c) c_int, .{ .name = "inet_pton" });
const c_inet_ntop = @extern(*const fn (c_int, *const anyopaque, [*]u8, u32) callconv(.c) ?[*:0]const u8, .{ .name = "inet_ntop" });

// WASI libc constants (lib/libc/include/generic-wasi/__header_sys_socket.h & __header_netinet_in.h)
const AF_UNSPEC: c_int = 0;
const AF_INET: c_int = 1;
const AF_INET6: c_int = 2;

const SOCK_DGRAM: c_int = 5; // __WASI_FILETYPE_SOCKET_DGRAM
const SOCK_STREAM: c_int = 6; // __WASI_FILETYPE_SOCKET_STREAM
const SOCK_CLOEXEC: c_int = 0x2000;
const SOCK_NONBLOCK: c_int = 0x4000;

const IPPROTO_IP: c_int = 0;
const IPPROTO_TCP: c_int = 6;
const IPPROTO_UDP: c_int = 17;
const IPPROTO_IPV6: c_int = 41;

const SOL_SOCKET: c_int = 0x7fffffff;
const SOL_IP: c_int = 0;
const SOL_TCP: c_int = 6;
const SOL_IPV6: c_int = 41;

const SO_REUSEADDR: c_int = 2;
const SO_TYPE: c_int = 3;
const SO_ERROR: c_int = 4;
const SO_SNDBUF: c_int = 7;
const SO_RCVBUF: c_int = 8;
const SO_KEEPALIVE: c_int = 9;
const SO_ACCEPTCONN: c_int = 30;
const SO_PROTOCOL: c_int = 38;
const SO_DOMAIN: c_int = 39;
const SO_RCVTIMEO: c_int = if (@sizeOf(c_long) == 4) 66 else 20;
const SO_SNDTIMEO: c_int = if (@sizeOf(c_long) == 4) 67 else 21;

const IP_TTL: c_int = 2;
const IPV6_UNICAST_HOPS: c_int = 16;
const IPV6_V6ONLY: c_int = 26;

const TCP_NODELAY: c_int = 1;
const TCP_KEEPIDLE: c_int = 4;
const TCP_KEEPINTVL: c_int = 5;
const TCP_KEEPCNT: c_int = 6;

const SHUT_RD: c_int = 1;
const SHUT_WR: c_int = 2;
const SHUT_RDWR: c_int = 3;

const MSG_OOB: c_int = 0x0001;
const MSG_PEEK: c_int = 0x0002;
const MSG_DONTROUTE: c_int = 0x0004;
const MSG_CTRUNC: c_int = 0x0008;
const MSG_TRUNC: c_int = 0x0020;
const MSG_DONTWAIT: c_int = 0x0040;
const MSG_EOR: c_int = 0x0080;
const MSG_WAITALL: c_int = 0x0100;
const MSG_NOSIGNAL: c_int = 0x4000;

// netdb.h constants (lib/libc/include/generic-wasip2/netdb.h)
const AI_PASSIVE: c_int = 0x01;
const AI_CANONNAME: c_int = 0x02;
const AI_NUMERICHOST: c_int = 0x04;
const AI_V4MAPPED: c_int = 0x08;
const AI_ALL: c_int = 0x10;
const AI_ADDRCONFIG: c_int = 0x20;
const AI_NUMERICSERV: c_int = 0x400;
const AI_KNOWN_MASK: c_int = AI_PASSIVE | AI_CANONNAME | AI_NUMERICHOST | AI_V4MAPPED | AI_ALL | AI_ADDRCONFIG | AI_NUMERICSERV;

const NI_NUMERICHOST: c_int = 0x01;
const NI_NUMERICSERV: c_int = 0x02;
const NI_NOFQDN: c_int = 0x04;
const NI_NAMEREQD: c_int = 0x08;
const NI_DGRAM: c_int = 0x10;
const NI_NUMERICSCOPE: c_int = 0x100;

const EAI_BADFLAGS: c_int = -1;
const EAI_NONAME: c_int = -2;
const EAI_AGAIN: c_int = -3;
const EAI_FAIL: c_int = -4;
const EAI_NODATA: c_int = -5;
const EAI_FAMILY: c_int = -6;
const EAI_SOCKTYPE: c_int = -7;
const EAI_SERVICE: c_int = -8;
const EAI_ADDRFAMILY: c_int = -9;
const EAI_MEMORY: c_int = -10;
const EAI_SYSTEM: c_int = -11;
const EAI_OVERFLOW: c_int = -12;

const SIZEOF_SOCKADDR_IN: u32 = 16;
const SIZEOF_SOCKADDR_IN6: u32 = 32;
const NSEC_PER_SEC: u64 = 1_000_000_000;

const Timeval = extern struct {
    tv_sec: i64,
    tv_usec: i64,
};

const Msghdr = extern struct {
    msg_name: ?*anyopaque,
    msg_namelen: u32,
    msg_iov: ?[*]wasi.iovec_t,
    msg_iovlen: c_int,
    msg_control: ?*anyopaque,
    msg_controllen: u32,
    msg_flags: c_int,
};

const Addrinfo = extern struct {
    ai_flags: c_int,
    ai_family: c_int,
    ai_socktype: c_int,
    ai_protocol: c_int,
    ai_addrlen: u32,
    ai_addr: ?*anyopaque,
    ai_canonname: ?[*:0]u8,
    ai_next: ?*Addrinfo,
};

/// Single allocation holding `struct addrinfo` + 16-byte-aligned `sockaddr_in`/`sockaddr_in6`
/// storage without requiring 16-byte alignment from `malloc`.
const AddrinfoNode = extern struct {
    ai: Addrinfo,
    addr_raw: [48]u8,
};

comptime {
    if (builtin.target.isWasiLibC() and
        (builtin.os.tag == .wasip2 or builtin.os.tag == .wasip3) and
        builtin.link_libc)
    {
        symbol(&socketWasi, "socket");
        symbol(&bindWasi, "bind");
        symbol(&connectWasi, "connect");
        symbol(&listenWasi, "listen");
        symbol(&acceptWasi, "accept");
        symbol(&accept4Wasi, "accept4");
        symbol(&sendWasi, "send");
        symbol(&sendtoWasi, "sendto");
        symbol(&sendmsgWasi, "sendmsg");
        symbol(&recvWasi, "recv");
        symbol(&recvfromWasi, "recvfrom");
        symbol(&recvmsgWasi, "recvmsg");
        symbol(&shutdownWasi, "shutdown");
        symbol(&getsocknameWasi, "getsockname");
        symbol(&getpeernameWasi, "getpeername");
        symbol(&getsockoptWasi, "getsockopt");
        symbol(&setsockoptWasi, "setsockopt");
        symbol(&getaddrinfoWasi, "getaddrinfo");
        symbol(&freeaddrinfoWasi, "freeaddrinfo");
        symbol(&getnameinfoWasi, "getnameinfo");
        symbol(&gaiStrerrorWasi, "gai_strerror");
    }
}

fn setErrno(e: wasi.errno_t) void {
    std.c._errno().* = @backingInt(e);
}

fn setFdErrno(fd: c_int, err: wasi.errno_t) void {
    if (builtin.os.tag == .wasip2 and err == .BADF) {
        var stat: wasi.fdstat_t = undefined;
        if (wasi.fd_fdstat_get(fd, &stat) == .SUCCESS) {
            setErrno(.NOTSOCK);
            return;
        }
    }
    setErrno(err);
}

fn parseSockaddr(addr_ptr: ?*const anyopaque, addrlen: u32) union(enum) {
    ok: net.IpSocketAddress,
    unspec,
    err: wasi.errno_t,
} {
    const raw_ptr = addr_ptr orelse return .{ .err = .INVAL };
    if (addrlen < 2) return .{ .err = .INVAL };
    const bytes: [*]const u8 = @ptrCast(raw_ptr);
    const family = std.mem.readInt(u16, bytes[0..2], .little);
    switch (family) {
        AF_UNSPEC => return .unspec,
        AF_INET => {
            if (addrlen < 8) return .{ .err = .INVAL };
            var out: net.IpSocketAddress = .{
                .family = .ipv4,
                .port = std.mem.readInt(u16, bytes[2..4], .big),
            };
            @memcpy(out.bytes[0..4], bytes[4..8]);
            return .{ .ok = out };
        },
        AF_INET6 => {
            if (addrlen < 28) return .{ .err = .INVAL };
            var out: net.IpSocketAddress = .{
                .family = .ipv6,
                .port = std.mem.readInt(u16, bytes[2..4], .big),
                .flow_info = std.mem.readInt(u32, bytes[4..8], .little),
                .scope_id = std.mem.readInt(u32, bytes[24..28], .little),
            };
            @memcpy(out.bytes[0..16], bytes[8..24]);
            return .{ .ok = out };
        },
        else => return .{ .err = .AFNOSUPPORT },
    }
}

fn writeSockaddr(addr: net.IpSocketAddress, out_ptr: ?*anyopaque, out_len: ?*u32) void {
    const len_ptr = out_len orelse return;
    var tmp: [32]u8 = @splat(0);
    const full_len: u32 = switch (addr.family) {
        .ipv4 => blk: {
            std.mem.writeInt(u16, tmp[0..2], AF_INET, .little);
            std.mem.writeInt(u16, tmp[2..4], addr.port, .big);
            @memcpy(tmp[4..8], addr.bytes[0..4]);
            break :blk SIZEOF_SOCKADDR_IN;
        },
        .ipv6 => blk: {
            std.mem.writeInt(u16, tmp[0..2], AF_INET6, .little);
            std.mem.writeInt(u16, tmp[2..4], addr.port, .big);
            std.mem.writeInt(u32, tmp[4..8], addr.flow_info, .little);
            @memcpy(tmp[8..24], addr.bytes[0..16]);
            std.mem.writeInt(u32, tmp[24..28], addr.scope_id, .little);
            break :blk SIZEOF_SOCKADDR_IN6;
        },
    };
    if (out_ptr) |dst_raw| {
        const dst: [*]u8 = @ptrCast(dst_raw);
        const copy_len = @min(len_ptr.*, full_len);
        if (copy_len > 0) @memcpy(dst[0..copy_len], tmp[0..copy_len]);
    }
    len_ptr.* = full_len;
}

fn translateSendFlags(flags: c_int) ?net.SockMsgFlags {
    const allowed = MSG_DONTWAIT | MSG_NOSIGNAL;
    if ((flags & ~allowed) != 0) return null;
    return .{
        .dontwait = (flags & MSG_DONTWAIT) != 0,
        .nosignal = (flags & MSG_NOSIGNAL) != 0,
    };
}

fn translateRecvFlags(flags: c_int) ?net.SockMsgFlags {
    const allowed = MSG_PEEK | MSG_TRUNC | MSG_DONTWAIT | MSG_WAITALL | MSG_NOSIGNAL;
    if ((flags & ~allowed) != 0) return null;
    return .{
        .peek = (flags & MSG_PEEK) != 0,
        .trunc = (flags & MSG_TRUNC) != 0,
        .dontwait = (flags & MSG_DONTWAIT) != 0,
        .waitall = (flags & MSG_WAITALL) != 0,
        .nosignal = (flags & MSG_NOSIGNAL) != 0,
    };
}

fn socketWasi(domain: c_int, sock_type: c_int, protocol: c_int) callconv(.c) c_int {
    p2_socket_ops.install();
    const family: net.IpAddressFamily = switch (domain) {
        AF_INET => .ipv4,
        AF_INET6 => .ipv6,
        else => {
            setErrno(.AFNOSUPPORT);
            return -1;
        },
    };

    const nonblocking = (sock_type & SOCK_NONBLOCK) != 0;
    const base_type = sock_type & ~(SOCK_NONBLOCK | SOCK_CLOEXEC);

    const kind: net.FdKind = switch (base_type) {
        SOCK_STREAM => blk: {
            if (protocol != 0 and protocol != IPPROTO_TCP) {
                setErrno(.PROTONOSUPPORT);
                return -1;
            }
            break :blk .tcp_socket;
        },
        SOCK_DGRAM => blk: {
            if (protocol != 0 and protocol != IPPROTO_UDP) {
                setErrno(.PROTONOSUPPORT);
                return -1;
            }
            break :blk .udp_socket;
        },
        else => {
            setErrno(.PROTONOSUPPORT);
            return -1;
        },
    };

    var fd: wasi.fd_t = -1;
    switch (net.sockCreate(kind, family, nonblocking, &fd)) {
        .SUCCESS => {
            p2_socket_ops.configure(fd);
            return fd;
        },
        else => |e| {
            setErrno(e);
            return -1;
        },
    }
}

fn bindWasi(sockfd: c_int, addr: ?*const anyopaque, addrlen: u32) callconv(.c) c_int {
    const parsed = parseSockaddr(addr, addrlen);
    const ip_addr = switch (parsed) {
        .ok => |a| a,
        .unspec => {
            setErrno(.AFNOSUPPORT);
            return -1;
        },
        .err => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    };
    switch (net.sockBind(sockfd, ip_addr)) {
        .SUCCESS => return 0,
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn connectWasi(sockfd: c_int, addr: ?*const anyopaque, addrlen: u32) callconv(.c) c_int {
    const parsed = parseSockaddr(addr, addrlen);
    switch (parsed) {
        .unspec => {
            switch (net.sockDisconnect(sockfd)) {
                .SUCCESS => return 0,
                else => |e| {
                    setFdErrno(sockfd, e);
                    return -1;
                },
            }
        },
        .err => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
        .ok => |ip_addr| {
            switch (net.sockConnect(sockfd, ip_addr)) {
                .SUCCESS => return 0,
                else => |e| {
                    setFdErrno(sockfd, e);
                    return -1;
                },
            }
        },
    }
}

fn listenWasi(sockfd: c_int, backlog: c_int) callconv(.c) c_int {
    const bl: u64 = if (backlog <= 0) 128 else @intCast(backlog);
    switch (net.sockListen(sockfd, bl)) {
        .SUCCESS => return 0,
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn acceptWasi(sockfd: c_int, addr: ?*anyopaque, addrlen: ?*u32) callconv(.c) c_int {
    return accept4Wasi(sockfd, addr, addrlen, 0);
}

fn accept4Wasi(sockfd: c_int, addr: ?*anyopaque, addrlen: ?*u32, flags: c_int) callconv(.c) c_int {
    if ((flags & ~(SOCK_NONBLOCK | SOCK_CLOEXEC)) != 0) {
        setErrno(.INVAL);
        return -1;
    }
    if (addr != null and addrlen == null) {
        setErrno(.INVAL);
        return -1;
    }
    const fdflags: wasi.fdflags_t = .{ .NONBLOCK = (flags & SOCK_NONBLOCK) != 0 };
    var new_fd: wasi.fd_t = -1;
    var peer_addr: net.IpSocketAddress = .{};
    const need_addr = addr != null;
    switch (net.sockAcceptAddr(sockfd, fdflags, &new_fd, if (need_addr) &peer_addr else null)) {
        .SUCCESS => {
            p2_socket_ops.configure(new_fd);
            if (need_addr) writeSockaddr(peer_addr, addr, addrlen);
            return new_fd;
        },
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn sendWasi(sockfd: c_int, buf: [*]const u8, len: usize, flags: c_int) callconv(.c) isize {
    return sendtoWasi(sockfd, buf, len, flags, null, 0);
}

fn sendtoWasi(
    sockfd: c_int,
    buf: [*]const u8,
    len: usize,
    flags: c_int,
    dest_addr: ?*const anyopaque,
    addrlen: u32,
) callconv(.c) isize {
    const mflags = translateSendFlags(flags) orelse {
        setErrno(.OPNOTSUPP);
        return -1;
    };
    var dest: ?net.IpSocketAddress = null;
    if (dest_addr != null or addrlen != 0) {
        switch (parseSockaddr(dest_addr, addrlen)) {
            .ok => |a| dest = a,
            .unspec => {
                setErrno(.AFNOSUPPORT);
                return -1;
            },
            .err => |e| {
                setFdErrno(sockfd, e);
                return -1;
            },
        }
    }
    const clamped_len = @min(len, @as(usize, std.math.maxInt(isize)));
    const iov = wasi.ciovec_t{ .base = buf, .len = clamped_len };
    var nwritten: usize = 0;
    switch (net.sockSendTo(sockfd, (&iov)[0..1], 1, mflags, dest, &nwritten)) {
        .SUCCESS => return @intCast(nwritten),
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn validateIovsTotal(comptime VecT: type, iovs: [*]const VecT, iovs_len: usize) bool {
    var total: usize = 0;
    for (0..iovs_len) |i| {
        total = std.math.add(usize, total, iovs[i].len) catch return false;
        if (total > @as(usize, std.math.maxInt(isize))) return false;
    }
    return true;
}

fn sendmsgWasi(sockfd: c_int, msg_opt: ?*const Msghdr, flags: c_int) callconv(.c) isize {
    const msg = msg_opt orelse {
        setErrno(.INVAL);
        return -1;
    };
    if (msg.msg_iovlen < 0 or msg.msg_iovlen > 1024) {
        setErrno(.INVAL);
        return -1;
    }
    if (msg.msg_controllen != 0) {
        setErrno(.OPNOTSUPP);
        return -1;
    }
    const mflags = translateSendFlags(flags) orelse {
        setErrno(.OPNOTSUPP);
        return -1;
    };
    var dest: ?net.IpSocketAddress = null;
    if (msg.msg_name != null or msg.msg_namelen != 0) {
        switch (parseSockaddr(msg.msg_name, msg.msg_namelen)) {
            .ok => |a| dest = a,
            .unspec => {
                setErrno(.AFNOSUPPORT);
                return -1;
            },
            .err => |e| {
                setFdErrno(sockfd, e);
                return -1;
            },
        }
    }
    const iovs_len: usize = @intCast(msg.msg_iovlen);
    const iovs: [*]const wasi.ciovec_t = if (iovs_len > 0) @ptrCast(msg.msg_iov orelse {
        setErrno(.INVAL);
        return -1;
    }) else undefined;
    if (iovs_len > 0 and !validateIovsTotal(wasi.ciovec_t, iovs, iovs_len)) {
        setErrno(.INVAL);
        return -1;
    }
    var nwritten: usize = 0;
    switch (net.sockSendTo(sockfd, iovs, iovs_len, mflags, dest, &nwritten)) {
        .SUCCESS => return @intCast(nwritten),
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn recvWasi(sockfd: c_int, buf: [*]u8, len: usize, flags: c_int) callconv(.c) isize {
    return recvfromWasi(sockfd, buf, len, flags, null, null);
}

fn recvfromWasi(
    sockfd: c_int,
    buf: [*]u8,
    len: usize,
    flags: c_int,
    src_addr: ?*anyopaque,
    addrlen: ?*u32,
) callconv(.c) isize {
    if (src_addr != null and addrlen == null) {
        setErrno(.INVAL);
        return -1;
    }
    const mflags = translateRecvFlags(flags) orelse {
        setErrno(.OPNOTSUPP);
        return -1;
    };
    const clamped_len = @min(len, @as(usize, std.math.maxInt(isize)));
    const iov = wasi.iovec_t{ .base = buf, .len = clamped_len };
    var nread: usize = 0;
    var out_flags: net.SockMsgFlags = .{};
    var sender: net.IpSocketAddress = .{};
    const want_src = src_addr != null;
    switch (net.sockRecvFrom(sockfd, (&iov)[0..1], 1, mflags, &nread, &out_flags, if (want_src) &sender else null)) {
        .SUCCESS => {
            if (want_src) writeSockaddr(sender, src_addr, addrlen);
            return @intCast(@min(nread, @as(usize, std.math.maxInt(isize))));
        },
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn recvmsgWasi(sockfd: c_int, msg_opt: ?*Msghdr, flags: c_int) callconv(.c) isize {
    const msg = msg_opt orelse {
        setErrno(.INVAL);
        return -1;
    };
    if (msg.msg_iovlen < 0 or msg.msg_iovlen > 1024) {
        setErrno(.INVAL);
        return -1;
    }
    const mflags = translateRecvFlags(flags) orelse {
        setErrno(.OPNOTSUPP);
        return -1;
    };
    const iovs_len: usize = @intCast(msg.msg_iovlen);
    const iovs: [*]const wasi.iovec_t = if (iovs_len > 0) (msg.msg_iov orelse {
        setErrno(.INVAL);
        return -1;
    }) else undefined;
    if (iovs_len > 0 and !validateIovsTotal(wasi.iovec_t, iovs, iovs_len)) {
        setErrno(.INVAL);
        return -1;
    }
    var nread: usize = 0;
    var out_flags: net.SockMsgFlags = .{};
    var sender: net.IpSocketAddress = .{};
    const want_src = msg.msg_name != null and msg.msg_namelen > 0;
    switch (net.sockRecvFrom(sockfd, iovs, iovs_len, mflags, &nread, &out_flags, if (want_src) &sender else null)) {
        .SUCCESS => {
            if (want_src) writeSockaddr(sender, msg.msg_name, &msg.msg_namelen);
            msg.msg_controllen = 0;
            msg.msg_flags = if (out_flags.trunc) MSG_TRUNC else 0;
            return @intCast(@min(nread, @as(usize, std.math.maxInt(isize))));
        },
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn shutdownWasi(sockfd: c_int, how: c_int) callconv(.c) c_int {
    if (how != SHUT_RD and how != SHUT_WR and how != SHUT_RDWR) {
        setErrno(.INVAL);
        return -1;
    }
    const sd: wasi.sdflags_t = .{
        .RD = (how & SHUT_RD) != 0,
        .WR = (how & SHUT_WR) != 0,
    };
    switch (net.sockShutdown(sockfd, sd)) {
        .SUCCESS => return 0,
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn getsocknameWasi(sockfd: c_int, addr: ?*anyopaque, addrlen: ?*u32) callconv(.c) c_int {
    if (addr == null or addrlen == null) {
        setErrno(.INVAL);
        return -1;
    }
    var local: net.IpSocketAddress = .{};
    switch (net.sockGetLocalAddr(sockfd, &local)) {
        .SUCCESS => {
            writeSockaddr(local, addr, addrlen);
            return 0;
        },
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn getpeernameWasi(sockfd: c_int, addr: ?*anyopaque, addrlen: ?*u32) callconv(.c) c_int {
    if (addr == null or addrlen == null) {
        setErrno(.INVAL);
        return -1;
    }
    var remote: net.IpSocketAddress = .{};
    switch (net.sockGetRemoteAddr(sockfd, &remote)) {
        .SUCCESS => {
            writeSockaddr(remote, addr, addrlen);
            return 0;
        },
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

fn writeOptInt(val: c_int, optval: ?[*]u8, optlen: ?*u32) c_int {
    const ov = optval orelse {
        setErrno(.INVAL);
        return -1;
    };
    const ol = optlen orelse {
        setErrno(.INVAL);
        return -1;
    };
    if (ol.* < @sizeOf(c_int)) {
        setErrno(.INVAL);
        return -1;
    }
    const src: [*]const u8 = @ptrCast(&val);
    @memcpy(ov[0..@sizeOf(c_int)], src[0..@sizeOf(c_int)]);
    ol.* = @sizeOf(c_int);
    return 0;
}

fn readOptInt(optval: ?[*]const u8, optlen: u32) ?c_int {
    const ov = optval orelse return null;
    if (optlen < @sizeOf(c_int)) return null;
    var val: c_int = 0;
    const dst: [*]u8 = @ptrCast(&val);
    @memcpy(dst[0..@sizeOf(c_int)], ov[0..@sizeOf(c_int)]);
    return val;
}

fn getsockoptWasi(sockfd: c_int, level: c_int, optname: c_int, optval: ?[*]u8, optlen: ?*u32) callconv(.c) c_int {
    var fam: net.IpAddressFamily = .ipv4;
    switch (net.sockGetFamily(sockfd, &fam)) {
        .SUCCESS => {},
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }

    const ov = optval orelse {
        setErrno(.INVAL);
        return -1;
    };
    const ol = optlen orelse {
        setErrno(.INVAL);
        return -1;
    };
    if (ol.* < @sizeOf(c_int)) {
        setErrno(.INVAL);
        return -1;
    }
    if (level == SOL_SOCKET and (optname == SO_RCVTIMEO or optname == SO_SNDTIMEO)) {
        if (ol.* < @sizeOf(Timeval)) {
            setErrno(.INVAL);
            return -1;
        }
        var ns: u64 = 0;
        const opt: net.SockOpt = if (optname == SO_RCVTIMEO) .so_rcvtimeo_ns else .so_sndtimeo_ns;
        switch (net.sockGetOptU64(sockfd, opt, &ns)) {
            .SUCCESS => {},
            else => |e| {
                setFdErrno(sockfd, e);
                return -1;
            },
        }
        const tv: Timeval = .{
            .tv_sec = @intCast(ns / NSEC_PER_SEC),
            .tv_usec = @intCast((ns % NSEC_PER_SEC) / 1000),
        };
        const src: [*]const u8 = @ptrCast(&tv);
        @memcpy(ov[0..@sizeOf(Timeval)], src[0..@sizeOf(Timeval)]);
        ol.* = @sizeOf(Timeval);
        return 0;
    }

    const opt: net.SockOpt = switch (level) {
        SOL_SOCKET => switch (optname) {
            SO_TYPE => .so_type,
            SO_DOMAIN => .so_domain,
            SO_PROTOCOL => .so_protocol,
            SO_ACCEPTCONN => .so_acceptconn,
            SO_ERROR => .so_error,
            SO_REUSEADDR => .so_reuseaddr,
            SO_KEEPALIVE => .so_keepalive,
            SO_RCVBUF => .so_rcvbuf,
            SO_SNDBUF => .so_sndbuf,
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        SOL_TCP => switch (optname) {
            TCP_NODELAY => .tcp_nodelay,
            TCP_KEEPIDLE => .tcp_keepidle_ns,
            TCP_KEEPINTVL => .tcp_keepintvl_ns,
            TCP_KEEPCNT => .tcp_keepcnt,
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        SOL_IP => switch (optname) {
            IP_TTL => blk: {
                if (fam != .ipv4) {
                    setErrno(.NOPROTOOPT);
                    return -1;
                }
                break :blk .ip_hop_limit;
            },
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        SOL_IPV6 => switch (optname) {
            IPV6_UNICAST_HOPS => blk: {
                if (fam != .ipv6) {
                    setErrno(.NOPROTOOPT);
                    return -1;
                }
                break :blk .ip_hop_limit;
            },
            IPV6_V6ONLY => .ipv6_v6only,
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        else => {
            setErrno(.NOPROTOOPT);
            return -1;
        },
    };

    var raw: u64 = 0;
    switch (net.sockGetOptU64(sockfd, opt, &raw)) {
        .SUCCESS => {},
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }

    const out_int: c_int = switch (opt) {
        .tcp_keepidle_ns, .tcp_keepintvl_ns => @intCast(@min(raw / NSEC_PER_SEC, @as(u64, std.math.maxInt(c_int)))),
        else => @intCast(@min(raw, @as(u64, std.math.maxInt(c_int)))),
    };
    return writeOptInt(out_int, optval, optlen);
}

fn setsockoptWasi(sockfd: c_int, level: c_int, optname: c_int, optval: ?[*]const u8, optlen: u32) callconv(.c) c_int {
    if (level == SOL_SOCKET and (optname == SO_RCVTIMEO or optname == SO_SNDTIMEO)) {
        const ov = optval orelse {
            setErrno(.INVAL);
            return -1;
        };
        if (optlen < @sizeOf(Timeval)) {
            setErrno(.INVAL);
            return -1;
        }
        var tv: Timeval = undefined;
        const dst: [*]u8 = @ptrCast(&tv);
        @memcpy(dst[0..@sizeOf(Timeval)], ov[0..@sizeOf(Timeval)]);
        if (tv.tv_sec < 0 or tv.tv_usec < 0 or tv.tv_usec >= 1_000_000) {
            setErrno(.DOM);
            return -1;
        }
        const ns: u64 = @as(u64, @intCast(tv.tv_sec)) *| NSEC_PER_SEC +| @as(u64, @intCast(tv.tv_usec)) *| 1000;
        const opt: net.SockOpt = if (optname == SO_RCVTIMEO) .so_rcvtimeo_ns else .so_sndtimeo_ns;
        switch (net.sockSetOptU64(sockfd, opt, ns)) {
            .SUCCESS => return 0,
            else => |e| {
                setFdErrno(sockfd, e);
                return -1;
            },
        }
    }

    var fam: net.IpAddressFamily = .ipv4;
    switch (net.sockGetFamily(sockfd, &fam)) {
        .SUCCESS => {},
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }

    const ival = readOptInt(optval, optlen) orelse {
        setErrno(.INVAL);
        return -1;
    };

    const opt: net.SockOpt = switch (level) {
        SOL_SOCKET => switch (optname) {
            SO_REUSEADDR => .so_reuseaddr,
            SO_KEEPALIVE => .so_keepalive,
            SO_RCVBUF => .so_rcvbuf,
            SO_SNDBUF => .so_sndbuf,
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        SOL_TCP => switch (optname) {
            TCP_NODELAY => .tcp_nodelay,
            TCP_KEEPIDLE => .tcp_keepidle_ns,
            TCP_KEEPINTVL => .tcp_keepintvl_ns,
            TCP_KEEPCNT => .tcp_keepcnt,
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        SOL_IP => switch (optname) {
            IP_TTL => blk: {
                if (fam != .ipv4) {
                    setErrno(.NOPROTOOPT);
                    return -1;
                }
                break :blk .ip_hop_limit;
            },
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        SOL_IPV6 => switch (optname) {
            IPV6_UNICAST_HOPS => blk: {
                if (fam != .ipv6) {
                    setErrno(.NOPROTOOPT);
                    return -1;
                }
                break :blk .ip_hop_limit;
            },
            IPV6_V6ONLY => .ipv6_v6only,
            else => {
                setErrno(.NOPROTOOPT);
                return -1;
            },
        },
        else => {
            setErrno(.NOPROTOOPT);
            return -1;
        },
    };

    const uval: u64 = switch (opt) {
        .so_reuseaddr, .so_keepalive, .tcp_nodelay, .ipv6_v6only => @intFromBool(ival != 0),
        .tcp_keepidle_ns, .tcp_keepintvl_ns => blk: {
            if (ival <= 0) {
                setErrno(.INVAL);
                return -1;
            }
            break :blk @as(u64, @intCast(ival)) *| NSEC_PER_SEC;
        },
        .ip_hop_limit => blk: {
            // POSIX allows -1 on IPV6_UNICAST_HOPS to mean default (64).
            if (optname == IPV6_UNICAST_HOPS and ival == -1) break :blk 64;
            if (ival <= 0 or ival > 255) {
                setErrno(.INVAL);
                return -1;
            }
            break :blk @intCast(ival);
        },
        else => blk: {
            if (ival <= 0) {
                setErrno(.INVAL);
                return -1;
            }
            break :blk @intCast(ival);
        },
    };

    switch (net.sockSetOptU64(sockfd, opt, uval)) {
        .SUCCESS => return 0,
        else => |e| {
            setFdErrno(sockfd, e);
            return -1;
        },
    }
}

// ============================================================================
// DNS / netdb.h (getaddrinfo, freeaddrinfo, getnameinfo, gai_strerror)
// ============================================================================

const WellKnownService = struct {
    name: []const u8,
    port: u16,
    tcp: bool,
    udp: bool,
};

const well_known_services = [_]WellKnownService{
    .{ .name = "ftp", .port = 21, .tcp = true, .udp = false },
    .{ .name = "ssh", .port = 22, .tcp = true, .udp = false },
    .{ .name = "smtp", .port = 25, .tcp = true, .udp = false },
    .{ .name = "domain", .port = 53, .tcp = true, .udp = true },
    .{ .name = "http", .port = 80, .tcp = true, .udp = false },
    .{ .name = "pop3", .port = 110, .tcp = true, .udp = false },
    .{ .name = "ntp", .port = 123, .tcp = false, .udp = true },
    .{ .name = "imap", .port = 143, .tcp = true, .udp = false },
    .{ .name = "ldap", .port = 389, .tcp = true, .udp = true },
    .{ .name = "https", .port = 443, .tcp = true, .udp = true },
    .{ .name = "submission", .port = 587, .tcp = true, .udp = false },
    .{ .name = "ldaps", .port = 636, .tcp = true, .udp = true },
    .{ .name = "imaps", .port = 993, .tcp = true, .udp = false },
    .{ .name = "pop3s", .port = 995, .tcp = true, .udp = false },
};

const ParsedService = struct {
    port: u16,
    allow_tcp: bool,
    allow_udp: bool,
};

fn parseServicePort(service: ?[*:0]const u8, numeric_only: bool) union(enum) { ok: ParsedService, err: c_int } {
    const srv_ptr = service orelse return .{ .ok = .{ .port = 0, .allow_tcp = true, .allow_udp = true } };
    const srv = std.mem.sliceTo(srv_ptr, 0);
    if (srv.len == 0) return .{ .err = EAI_SERVICE };

    // Try decimal port number first.
    var all_digits = true;
    var port: u32 = 0;
    for (srv) |ch| {
        if (ch < '0' or ch > '9') {
            all_digits = false;
            break;
        }
        port = port * 10 + (ch - '0');
        if (port > 65535) return .{ .err = EAI_SERVICE };
    }
    if (all_digits) return .{ .ok = .{ .port = @intCast(port), .allow_tcp = true, .allow_udp = true } };
    if (numeric_only) return .{ .err = EAI_NONAME };

    for (well_known_services) |entry| {
        if (std.ascii.eqlIgnoreCase(srv, entry.name)) {
            return .{ .ok = .{ .port = entry.port, .allow_tcp = entry.tcp, .allow_udp = entry.udp } };
        }
    }
    return .{ .err = EAI_SERVICE };
}

fn allocAddrinfoNode(
    addr: net.IpSocketAddress,
    socktype: c_int,
    protocol: c_int,
    canon: ?[]const u8,
) ?*AddrinfoNode {
    const mem = c_malloc(@sizeOf(AddrinfoNode)) orelse return null;
    const node: *AddrinfoNode = @ptrCast(@alignCast(mem));
    node.* = .{
        .ai = .{
            .ai_flags = 0,
            .ai_family = if (addr.family == .ipv4) AF_INET else AF_INET6,
            .ai_socktype = socktype,
            .ai_protocol = protocol,
            .ai_addrlen = if (addr.family == .ipv4) SIZEOF_SOCKADDR_IN else SIZEOF_SOCKADDR_IN6,
            .ai_addr = null,
            .ai_canonname = null,
            .ai_next = null,
        },
        .addr_raw = @splat(0),
    };
    const aligned_addr = std.mem.alignForward(usize, @intFromPtr(&node.addr_raw), 16);
    const aligned_ptr: *anyopaque = @ptrFromInt(aligned_addr);
    node.ai.ai_addr = aligned_ptr;
    var alen: u32 = SIZEOF_SOCKADDR_IN6;
    writeSockaddr(addr, aligned_ptr, &alen);
    node.ai.ai_addrlen = alen;

    if (canon) |cname| {
        const cmem = c_malloc(cname.len + 1) orelse {
            c_free(@ptrCast(node));
            return null;
        };
        @memcpy(cmem[0..cname.len], cname);
        cmem[cname.len] = 0;
        node.ai.ai_canonname = @ptrCast(cmem);
    }
    return node;
}

fn getaddrinfoWasi(
    node_opt: ?[*:0]const u8,
    service_opt: ?[*:0]const u8,
    hints_opt: ?*const Addrinfo,
    res_out: *?*Addrinfo,
) callconv(.c) c_int {
    res_out.* = null;
    if (node_opt == null and service_opt == null) return EAI_NONAME;

    var ai_flags: c_int = 0;
    var ai_family: c_int = AF_UNSPEC;
    var ai_socktype: c_int = 0;
    var ai_protocol: c_int = 0;

    if (hints_opt) |h| {
        if ((h.ai_flags & ~AI_KNOWN_MASK) != 0) return EAI_BADFLAGS;
        ai_flags = h.ai_flags;
        ai_family = h.ai_family;
        ai_socktype = h.ai_socktype;
        ai_protocol = h.ai_protocol;
    }

    if (ai_family != AF_UNSPEC and ai_family != AF_INET and ai_family != AF_INET6) {
        return EAI_FAMILY;
    }
    if (ai_socktype != 0 and ai_socktype != SOCK_STREAM and ai_socktype != SOCK_DGRAM) {
        return EAI_SOCKTYPE;
    }
    if (ai_protocol != 0 and ai_protocol != IPPROTO_TCP and ai_protocol != IPPROTO_UDP) {
        return EAI_SOCKTYPE;
    }
    if (ai_socktype == SOCK_STREAM and ai_protocol == IPPROTO_UDP) return EAI_SOCKTYPE;
    if (ai_socktype == SOCK_DGRAM and ai_protocol == IPPROTO_TCP) return EAI_SOCKTYPE;

    const parsed_srv = switch (parseServicePort(service_opt, (ai_flags & AI_NUMERICSERV) != 0)) {
        .ok => |ps| ps,
        .err => |e| return e,
    };
    const port = parsed_srv.port;

    const SockProto = struct { st: c_int, pr: c_int };
    var combos_buf: [2]SockProto = undefined;
    var ncombos: usize = 0;
    if (ai_socktype == 0 and ai_protocol == 0) {
        if (parsed_srv.allow_tcp) {
            combos_buf[ncombos] = .{ .st = SOCK_STREAM, .pr = IPPROTO_TCP };
            ncombos += 1;
        }
        if (parsed_srv.allow_udp) {
            combos_buf[ncombos] = .{ .st = SOCK_DGRAM, .pr = IPPROTO_UDP };
            ncombos += 1;
        }
    } else if (ai_socktype == SOCK_STREAM or ai_protocol == IPPROTO_TCP) {
        if (!parsed_srv.allow_tcp) return EAI_SERVICE;
        combos_buf[0] = .{ .st = SOCK_STREAM, .pr = IPPROTO_TCP };
        ncombos = 1;
    } else {
        if (!parsed_srv.allow_udp) return EAI_SERVICE;
        combos_buf[0] = .{ .st = SOCK_DGRAM, .pr = IPPROTO_UDP };
        ncombos = 1;
    }
    if (ncombos == 0) return EAI_SERVICE;

    var addrs: [64]net.IpSocketAddress = undefined;
    var naddrs: usize = 0;
    var canon_slice: ?[]const u8 = null;

    if (node_opt == null) {
        const passive = (ai_flags & AI_PASSIVE) != 0;
        if (ai_family == AF_UNSPEC or ai_family == AF_INET) {
            var a4: net.IpSocketAddress = .{ .family = .ipv4, .port = port };
            if (!passive) {
                a4.bytes[0] = 127;
                a4.bytes[3] = 1;
            }
            addrs[naddrs] = a4;
            naddrs += 1;
        }
        if (ai_family == AF_UNSPEC or ai_family == AF_INET6) {
            var a6: net.IpSocketAddress = .{ .family = .ipv6, .port = port };
            if (!passive) a6.bytes[15] = 1;
            addrs[naddrs] = a6;
            naddrs += 1;
        }
    } else {
        const node_z = node_opt.?;
        const node_s = std.mem.sliceTo(node_z, 0);
        if (node_s.len == 0) return EAI_NONAME;

        // Parse numeric IPv4 / IPv6 literals directly without invoking host DNS.
        var v4_bytes: [4]u8 = undefined;
        var v6_bytes: [16]u8 = undefined;
        var numeric_matched = false;

        if (c_inet_pton(AF_INET, node_z, @ptrCast(&v4_bytes)) == 1) {
            numeric_matched = true;
            if (ai_family == AF_UNSPEC or ai_family == AF_INET) {
                var a4: net.IpSocketAddress = .{ .family = .ipv4, .port = port };
                @memcpy(a4.bytes[0..4], &v4_bytes);
                addrs[naddrs] = a4;
                naddrs += 1;
            } else if (ai_family == AF_INET6 and (ai_flags & AI_V4MAPPED) != 0) {
                var a6: net.IpSocketAddress = .{ .family = .ipv6, .port = port };
                a6.bytes[10] = 0xff;
                a6.bytes[11] = 0xff;
                @memcpy(a6.bytes[12..16], &v4_bytes);
                addrs[naddrs] = a6;
                naddrs += 1;
            } else {
                return EAI_ADDRFAMILY;
            }
            if ((ai_flags & AI_CANONNAME) != 0) canon_slice = node_s;
        } else {
            // Handle optional numeric %scope_id on IPv6 literal; reject malformed scope suffixes.
            var scope_id: u32 = 0;
            var ip6_buf: [64]u8 = undefined;
            var ip6_z: ?[*:0]const u8 = node_z;
            if (std.mem.indexOfScalar(u8, node_s, '%')) |pct| {
                const scope_str = node_s[pct + 1 ..];
                if (pct == 0 or pct >= ip6_buf.len or scope_str.len == 0) return EAI_NONAME;
                scope_id = std.fmt.parseInt(u32, scope_str, 10) catch return EAI_NONAME;
                @memcpy(ip6_buf[0..pct], node_s[0..pct]);
                ip6_buf[pct] = 0;
                ip6_z = @ptrCast(&ip6_buf);
            }
            if (ip6_z) |z| {
                if (c_inet_pton(AF_INET6, z, @ptrCast(&v6_bytes)) == 1) {
                    numeric_matched = true;
                    if (ai_family == AF_UNSPEC or ai_family == AF_INET6) {
                        var a6: net.IpSocketAddress = .{
                            .family = .ipv6,
                            .port = port,
                            .scope_id = scope_id,
                        };
                        @memcpy(a6.bytes[0..16], &v6_bytes);
                        addrs[naddrs] = a6;
                        naddrs += 1;
                    } else {
                        return EAI_ADDRFAMILY;
                    }
                    if ((ai_flags & AI_CANONNAME) != 0) canon_slice = node_s;
                }
            }
        }

        if (!numeric_matched) {
            if ((ai_flags & AI_NUMERICHOST) != 0) return EAI_NONAME;
            const want_v4mapped = ai_family == AF_INET6 and (ai_flags & AI_V4MAPPED) != 0;
            const filter: ?net.IpAddressFamily = if (ai_family == AF_INET)
                .ipv4
            else if (ai_family == AF_INET6 and !want_v4mapped)
                .ipv6
            else
                null;

            var raw_ips: [64]net.IpAddress = undefined;
            var raw_count: usize = 0;
            switch (net.resolveAddressesFiltered(node_s, filter, &raw_ips, &raw_count)) {
                .success => {},
                .access_denied => {
                    setErrno(.ACCES);
                    return EAI_SYSTEM;
                },
                .invalid_argument, .name_unresolvable => return EAI_NONAME,
                .temporary_resolver_failure => return EAI_AGAIN,
                .permanent_resolver_failure, .other => return EAI_FAIL,
            }

            for (raw_ips[0..raw_count]) |ip| {
                const fam_match = (ai_family == AF_UNSPEC) or
                    (ai_family == AF_INET and ip.family == .ipv4) or
                    (ai_family == AF_INET6 and ip.family == .ipv6);
                if (fam_match and naddrs < addrs.len) {
                    addrs[naddrs] = .{
                        .family = ip.family,
                        .port = port,
                        .bytes = ip.bytes,
                    };
                    naddrs += 1;
                }
            }
            if (want_v4mapped and (naddrs == 0 or (ai_flags & AI_ALL) != 0)) {
                for (raw_ips[0..raw_count]) |ip| {
                    if (ip.family == .ipv4 and naddrs < addrs.len) {
                        var a6: net.IpSocketAddress = .{ .family = .ipv6, .port = port };
                        a6.bytes[10] = 0xff;
                        a6.bytes[11] = 0xff;
                        @memcpy(a6.bytes[12..16], ip.bytes[0..4]);
                        addrs[naddrs] = a6;
                        naddrs += 1;
                    }
                }
            }
            if (naddrs == 0) return EAI_NONAME;
            if ((ai_flags & AI_CANONNAME) != 0) canon_slice = node_s;
        }
    }

    var head: ?*Addrinfo = null;
    var tail: ?*Addrinfo = null;
    var first = true;
    for (addrs[0..naddrs]) |a| {
        for (combos_buf[0..ncombos]) |combo| {
            const node = allocAddrinfoNode(a, combo.st, combo.pr, if (first) canon_slice else null) orelse {
                freeaddrinfoWasi(head);
                return EAI_MEMORY;
            };
            first = false;
            if (tail) |t| {
                t.ai_next = &node.ai;
            } else {
                head = &node.ai;
            }
            tail = &node.ai;
        }
    }

    res_out.* = head;
    return 0;
}

fn freeaddrinfoWasi(res: ?*Addrinfo) callconv(.c) void {
    var cur = res;
    while (cur) |ai| {
        const next = ai.ai_next;
        if (ai.ai_canonname) |cn| c_free(@ptrCast(cn));
        const node: *AddrinfoNode = @fieldParentPtr("ai", ai);
        c_free(@ptrCast(node));
        cur = next;
    }
}

fn getnameinfoWasi(
    sa: ?*const anyopaque,
    salen: u32,
    host: ?[*]u8,
    hostlen: u32,
    serv: ?[*]u8,
    servlen: u32,
    flags: c_int,
) callconv(.c) c_int {
    const NI_KNOWN_MASK: c_int = NI_NUMERICHOST | NI_NUMERICSERV | NI_NOFQDN | NI_NAMEREQD | NI_DGRAM | NI_NUMERICSCOPE;
    if ((flags & ~NI_KNOWN_MASK) != 0) return EAI_BADFLAGS;
    if ((host == null or hostlen == 0) and (serv == null or servlen == 0)) {
        if (host != null or serv != null) return EAI_OVERFLOW;
        return EAI_NONAME;
    }
    if ((host != null and hostlen == 0) or (serv != null and servlen == 0)) {
        return EAI_OVERFLOW;
    }

    const parsed = parseSockaddr(sa, salen);
    const ip_addr = switch (parsed) {
        .ok => |a| a,
        .unspec => return EAI_FAMILY,
        .err => return EAI_FAMILY,
    };

    if (host) |hbuf| {
        if ((flags & NI_NAMEREQD) != 0 and (flags & NI_NUMERICHOST) == 0) {
            return EAI_NONAME;
        }
        const af: c_int = if (ip_addr.family == .ipv4) AF_INET else AF_INET6;
        var tmp_host: [64]u8 = undefined;
        if (c_inet_ntop(af, @ptrCast(&ip_addr.bytes), &tmp_host, tmp_host.len) == null) {
            return EAI_FAIL;
        }
        var hlen = std.mem.sliceTo(&tmp_host, 0).len;
        if (ip_addr.family == .ipv6 and ip_addr.scope_id != 0) {
            const suffix = std.fmt.bufPrint(tmp_host[hlen..], "%{d}", .{ip_addr.scope_id}) catch return EAI_OVERFLOW;
            hlen += suffix.len;
        }
        if (hlen + 1 > hostlen) return EAI_OVERFLOW;
        @memcpy(hbuf[0..hlen], tmp_host[0..hlen]);
        hbuf[hlen] = 0;
    }

    if (serv) |sbuf| {
        var resolved_name: ?[]const u8 = null;
        if ((flags & NI_NUMERICSERV) == 0) {
            const is_dgram = (flags & NI_DGRAM) != 0;
            for (well_known_services) |entry| {
                if (entry.port == ip_addr.port and (if (is_dgram) entry.udp else entry.tcp)) {
                    resolved_name = entry.name;
                    break;
                }
            }
        }
        if (resolved_name) |sname| {
            if (sname.len + 1 > servlen) return EAI_OVERFLOW;
            @memcpy(sbuf[0..sname.len], sname);
            sbuf[sname.len] = 0;
        } else {
            var port_buf: [8]u8 = undefined;
            const port_str = std.fmt.bufPrint(&port_buf, "{d}", .{ip_addr.port}) catch return EAI_OVERFLOW;
            if (port_str.len + 1 > servlen) return EAI_OVERFLOW;
            @memcpy(sbuf[0..port_str.len], port_str);
            sbuf[port_str.len] = 0;
        }
    }

    return 0;
}

fn gaiStrerrorWasi(errcode: c_int) callconv(.c) [*:0]const u8 {
    return switch (errcode) {
        0 => "Success",
        EAI_BADFLAGS => "Invalid value for ai_flags",
        EAI_NONAME => "Name or service not known",
        EAI_AGAIN => "Temporary failure in name resolution",
        EAI_FAIL => "Non-recoverable failure in name resolution",
        EAI_NODATA => "No address associated with hostname",
        EAI_FAMILY => "ai_family not supported",
        EAI_SOCKTYPE => "ai_socktype not supported",
        EAI_SERVICE => "Servname not supported for ai_socktype",
        EAI_ADDRFAMILY => "Address family for hostname not supported",
        EAI_MEMORY => "Memory allocation failure",
        EAI_SYSTEM => "System error",
        EAI_OVERFLOW => "Argument buffer overflow",
        else => "Unknown error",
    };
}
