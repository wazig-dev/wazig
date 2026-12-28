const std = @import("std");

export fn zigGetErrno() c_int {
    return std.c._errno().*;
}

export fn zigSetErrno(value: c_int) void {
    std.c._errno().* = value;
}
