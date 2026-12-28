const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const link_step = b.step("link", "Link the WASI Preview 2 socket tests");
    const run_step = b.step("run", "Run the WASI Preview 2 socket tests");
    b.default_step = link_step;
    const files = b.addWriteFiles();
    _ = files.add("regular.txt", "regular file contents");

    for ([_]std.Target.Os.Tag{ .wasip2, .wasip3 }) |os_tag| {
        for ([_]bool{ true, false }) |use_lld| {
            const exe = b.addExecutable(.{
                .name = b.fmt("wasi-sockets-{t}-{s}", .{ os_tag, if (use_lld) "lld" else "self-hosted" }),
                .root_module = b.createModule(.{
                    .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = os_tag }),
                    .optimize = optimize,
                    .link_libc = true,
                }),
                .use_lld = use_lld,
            });
            exe.root_module.addCSourceFile(.{ .file = b.path("main.c") });
            link_step.dependOn(&exe.step);

            const run = if (os_tag == .wasip2)
                b.addSystemCommand(&.{
                    "wasmtime",
                    "run",
                    "-S",
                    "inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y,network-error-code=y",
                })
            else
                b.addSystemCommand(&.{
                    "wasmtime",
                    "run",
                    "-W",
                    "component-model-async=y,component-model-async-stackful=y,component-model-more-async-builtins=y",
                    "-S",
                    "p3=y,inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y",
                });
            run.addArg("--dir");
            run.addDirectoryArg2(files.getDirectory(), .{ .suffix = "::/files" });
            run.addArtifactArg(exe);
            run.expectStdOutEqual("ok\n");
            run_step.dependOn(&run.step);

            if (os_tag == .wasip2 and use_lld) {
                const denied = b.addSystemCommand(&.{ "wasmtime", "run", "-S", "tcp=y,udp=y,network-error-code=y" });
                denied.addArtifactArg(exe);
                denied.addArg("network-denied");
                denied.expectStdOutEqual("denied\n");
                run_step.dependOn(&denied.step);

                const input_ready = b.addSystemCommand(&.{
                    "wasmtime",
                    "run",
                    "-S",
                    "inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y,network-error-code=y",
                });
                input_ready.addArg("--dir");
                input_ready.addDirectoryArg2(files.getDirectory(), .{ .suffix = "::/files" });
                input_ready.addArtifactArg(exe);
                input_ready.addArg("mixed-only");
                input_ready.setStdIn(.{ .bytes = "input" });
                input_ready.expectStdOutEqual("ok\n");
                run_step.dependOn(&input_ready.step);

                const delayed = b.addSystemCommand(&.{
                    "sh",
                    "-c",
                    \\(sleep 0.05; printf x) | wasmtime run -S inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y,network-error-code=y --dir "$2::/files" "$1" mixed-delayed
                    ,
                    "sh",
                });
                delayed.addArtifactArg(exe);
                delayed.addDirectoryArg(files.getDirectory());
                delayed.expectStdOutEqual("ok\n");
                run_step.dependOn(&delayed.step);

                for ([_][]const u8{ "stdin-zero-no-socket", "stdin-zero-socket" }) |mode| {
                    const zero_timeout = b.addSystemCommand(&.{
                        "sh",
                        "-c",
                        \\(sleep 0.3; printf z) | wasmtime run -S inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y,network-error-code=y --dir "$2::/files" "$1" "$3"
                        ,
                        "sh",
                    });
                    zero_timeout.addArtifactArg(exe);
                    zero_timeout.addDirectoryArg(files.getDirectory());
                    zero_timeout.addArg(mode);
                    zero_timeout.expectStdOutEqual("ok\n");
                    run_step.dependOn(&zero_timeout.step);
                }

                const external_cases = [_]struct {
                    server_mode: []const u8,
                    client_mode: []const u8,
                    port: []const u8,
                }{
                    .{ .server_mode = "receive", .client_mode = "send-exit", .port = "32170" },
                    .{ .server_mode = "reset", .client_mode = "send-flush-error", .port = "32171" },
                    .{ .server_mode = "reset", .client_mode = "reset-connection", .port = "32172" },
                    .{ .server_mode = "noaccept", .client_mode = "connect-timeout", .port = "32173" },
                };
                for (external_cases) |case| {
                    const external = b.addSystemCommand(&.{
                        "sh",
                        "-c",
                        \\python3 "$2" "$3" "$5" & server=$!
                        \\sleep 0.1
                        \\wasmtime run -S inherit-network=y,allow-ip-name-lookup=y,tcp=y,udp=y,network-error-code=y "$1" "$4" "$5"
                        \\client_status=$?
                        \\wait $server
                        \\server_status=$?
                        \\test $client_status -eq 0 -a $server_status -eq 0
                        ,
                        "sh",
                    });
                    external.addArtifactArg(exe);
                    external.addFileArg(b.path("server.py"));
                    external.addArg(case.server_mode);
                    external.addArg(case.client_mode);
                    external.addArg(case.port);
                    run_step.dependOn(&external.step);
                }
            }
        }
    }
}
