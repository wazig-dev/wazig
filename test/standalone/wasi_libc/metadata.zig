//! Waits for a timer. The world in `metadata.s` has another version of the clock, and no `wasi:cli/run`.
const std = @import("std");
const wasi = std.os.wasi;

pub fn main(init: std.process.Init) !void {
    var timer = std.mem.zeroes(wasi.subscription_t);
    timer.u.tag = .CLOCK;
    timer.u.u.clock.id = .MONOTONIC;
    timer.u.u.clock.timeout = 20 * std.time.ns_per_ms;
    var event: wasi.event_t = undefined;
    var count: usize = undefined;
    if (wasi.poll_oneoff(&timer, &event, 1, &count) != .SUCCESS) return error.PollFailed;
    if (event.@"error" != .SUCCESS) return error.TimerFailed;
    try std.Io.File.stdout().writeStreamingAll(init.io, "ok\n");
}
