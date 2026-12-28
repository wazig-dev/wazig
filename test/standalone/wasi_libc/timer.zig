//! Waits with `poll_oneoff` for a duration and for a point in time.
const std = @import("std");
const wasi = std.os.wasi;

fn now(clock: wasi.clockid_t) !u64 {
    var time: wasi.timestamp_t = undefined;
    if (wasi.clock_time_get(clock, 1, &time) != .SUCCESS) return error.ClockFailed;
    return time;
}

pub fn main() !void {
    const duration = 20 * std.time.ns_per_ms;
    for ([_]wasi.clockid_t{ .MONOTONIC, .REALTIME }) |clock| {
        for ([_]bool{ false, true }) |is_absolute| {
            const start = try now(.MONOTONIC);
            var timer = std.mem.zeroes(wasi.subscription_t);
            timer.userdata = 5;
            timer.u.tag = .CLOCK;
            timer.u.u.clock = .{
                .id = clock,
                .timeout = if (is_absolute) try now(clock) + duration else duration,
                .precision = 0,
                .flags = if (is_absolute) wasi.SUBSCRIPTION_CLOCK_ABSTIME else 0,
            };
            var event: wasi.event_t = undefined;
            var count: usize = 0;
            if (wasi.poll_oneoff(&timer, &event, 1, &count) != .SUCCESS) return error.PollFailed;
            if (count != 1 or event.userdata != 5 or event.type != .CLOCK or event.@"error" != .SUCCESS) return error.WrongEvent;
            if (try now(.MONOTONIC) - start < duration - std.time.ns_per_ms) return error.TooEarly;
        }
    }
}
