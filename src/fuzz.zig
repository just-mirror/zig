const builtin = @import("builtin");
const Compilation = @import("Compilation.zig");
const fuzz_options = @import("fuzz_options");
const std = @import("std");
const Module = @import("Module.zig");
const Zcu = @import("Zcu.zig");

const CompilationContext = struct {
    environ_map: std.process.Environ.Map,
    gpa: std.mem.Allocator,
    io: std.Io,
    thread_limit: usize,
    tmp_dir: std.testing.TmpDir,
    self_exe_path: ?[]const u8,
    dirs: std.zig.Directories,
    resolved_target: Module.ResolvedTarget,

    fn init(
        environ: std.process.Environ,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
    ) !CompilationContext {
        const environ_map = try environ.createMap(arena);
        const thread_limit = 1; // determinism
        {
            const limit: std.Io.Limit = .limited(thread_limit - 1);
            std.testing.io_instance.setAsyncLimit(limit);
            std.testing.io_instance.concurrent_limit = limit;
            try Zcu.PerThread.Id.allocate(arena, @max(thread_limit, 2));
        }
        var tmp_dir = std.testing.tmpDir(.{});
        errdefer tmp_dir.cleanup();
        try tmp_dir.parent_dir.createDirPath(io, tmp_dir.sub_path ++ std.Io.Dir.path.sep_str ++ "src");
        const self_exe_path =
            if (builtin.os.tag != .wasi) try std.process.executablePathAlloc(io, arena);
        var dirs: std.zig.Directories = .init(arena, io, .{
            .override_zig_lib = null,
            .override_global_cache = null,
            .build_root = std.testing.TmpDir.parent_dir_path ++ std.Io.Dir.path.sep_str ++
                tmp_dir.sub_path,
            .local_cache_strat = .{
                .override = std.testing.TmpDir.parent_dir_path ++ std.Io.Dir.path.sep_str ++
                    tmp_dir.sub_path ++ std.Io.Dir.path.sep_str ++
                    ".zig-cache",
            },
            .preopens = .empty,
            .self_exe_path = self_exe_path,
            .environ_map = &environ_map,
            .cwd = try std.zig.getResolvedCwd(io, arena),
        });
        errdefer dirs.deinit(io);
        return .{
            .environ_map = environ_map,
            .gpa = gpa,
            .io = io,
            .thread_limit = thread_limit,
            .tmp_dir = tmp_dir,
            .self_exe_path = if (@TypeOf(self_exe_path) != void) self_exe_path else null,
            .dirs = dirs,
            .resolved_target = .{
                .result = std.zig.resolveTargetQueryOrFatal(io, arena, .{}),
                .is_native_os = true,
                .is_native_abi = true,
                .is_explicit_musl_version = false,
                .is_explicit_dynamic_linker = false,
            },
        };
    }
    fn deinit(ctx: *CompilationContext) void {
        ctx.tmp_dir.cleanup();
        ctx.dirs.deinit(ctx.io);
        ctx.* = undefined;
    }
    fn testIncrementalDebugInfo(ctx: CompilationContext, smith: *std.testing.Smith) anyerror!void {
        var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const config: Compilation.Config = try .resolve(.{
            .output_mode = smith.value(std.lang.OutputMode),
            .resolved_target = ctx.resolved_target,
            .is_test = false,
            .have_zcu = true,
            .emit_bin = true,
            .incremental = true,
        });

        var mods: [10]*Module = undefined;
        const mods_len = smith.valueRangeAtMost(u32, 1, mods.len);
        for (0.., mods[0..mods_len], 'a'..) |mod_index, *mod, stem| {
            const parent_mod_index: usize =
                if (mod_index > 0) smith.valueRangeLessThan(u32, 0, @intCast(mod_index)) else 0;

            var name: [8]u8 = undefined;
            mod.* = try .create(arena, .{
                .paths = .{
                    .root = try .fromRoot(arena, &ctx.dirs, .build_root, "src"),
                    .root_src_path = try arena.dupe(u8, [1]u8{@intCast(stem)} ++ ".zig"),
                },
                .fully_qualified_name = try arena.dupe(u8, name[0..smith.sliceWeighted(&name, &.{
                    .rangeAtMost(u32, 1, name.len, 1),
                }, &.{
                    .rangeAtMost(u8, '!', '~', 1),
                })]),
                .cc_argv = &.{},
                .inherited = .{
                    .resolved_target = if (mod_index == 0) ctx.resolved_target else null,
                },
                .global = config,
                .parent = if (mod_index > 0) mods[parent_mod_index] else null,
            });
            for (0.., mods[parent_mod_index..mod_index]) |dep_index, dep_mod|
                if (dep_index == 0 or smith.boolWeighted(3, 1))
                    try dep_mod.deps.put(
                        arena,
                        try arena.dupe(u8, name[0..smith.sliceWeighted(&name, &.{
                            .rangeAtMost(u32, 1, name.len, 1),
                        }, &.{
                            .rangeAtMost(u8, '!', '~', 1),
                        })]),
                        mod.*,
                    );

            if (smith.eos()) break;
        }

        var diag: Compilation.CreateDiagnostic = undefined;
        const comp: *Compilation = try .create(ctx.gpa, arena, ctx.io, &diag, .{
            .dirs = ctx.dirs,
            .thread_limit = ctx.thread_limit,
            .self_exe_path = ctx.self_exe_path,
            .config = config,
            .root_mod = mods[0],
            .root_name = "output",
            .cache_mode = .incremental,
            .emit_bin = .yes_cache,
            .environ_map = &ctx.environ_map,
        });
        defer comp.destroy();
        const emit_name = try std.zig.binNameAlloc(arena, .{
            .root_name = "output",
            .cpu_arch = ctx.resolved_target.result.cpu.arch,
            .os_tag = ctx.resolved_target.result.os.tag,
            .ofmt = ctx.resolved_target.result.ofmt,
            .abi = ctx.resolved_target.result.abi,
            .output_mode = config.output_mode,
        });

        var mtime: std.Io.Timestamp = .now(ctx.io, .real);
        var file_exists: std.bit_set.Static(26) = .empty;
        while (!smith.eos()) : (mtime = mtime.addDuration(.fromSeconds(2))) {
            for (0.., 'a'..'z' + 1) |file_index, stem| {
                const src_path = ctx.tmp_dir.sub_path ++ std.Io.Dir.path.sep_str ++
                    "src" ++ std.Io.Dir.path.sep_str ++
                    [1]u8{@intCast(stem)} ++ ".zig";
                if (file_index < mods_len or smith.boolWeighted(5, 1)) {
                    const token_smith: std.zig.TokenSmith = .gen(smith);
                    const file = try ctx.tmp_dir.parent_dir.createFile(ctx.io, src_path, .{});
                    defer file.close(ctx.io);
                    try file.writeStreamingAll(ctx.io, token_smith.source());
                    try file.setTimestamps(ctx.io, .{ .modify_timestamp = .{ .new = mtime } });
                    file_exists.set(file_index);
                } else if (file_exists.isSet(file_index)) {
                    try ctx.tmp_dir.parent_dir.deleteFile(ctx.io, src_path);
                    file_exists.unset(file_index);
                }
            }

            try comp.update(.none);
            if (comp.anyErrors()) continue;

            if (fuzz_options.llvm_dwarfdump) |llvm_dwarfdump| {
                const result = try std.process.run(ctx.gpa, ctx.io, .{
                    .argv = &.{
                        llvm_dwarfdump,
                        "--verify",
                        "--verify-num-threads=0",
                        try std.Io.Dir.path.join(arena, &.{
                            std.testing.TmpDir.parent_dir_path ++ std.Io.Dir.path.sep_str ++
                                ctx.tmp_dir.sub_path ++ std.Io.Dir.path.sep_str ++
                                ".zig-cache" ++ std.Io.Dir.path.sep_str ++
                                "o" ++ std.Io.Dir.path.sep_str ++
                                std.Build.Cache.binToHex(comp.digest.?),
                            emit_name,
                        }),
                    },
                });
                defer {
                    ctx.gpa.free(result.stdout);
                    ctx.gpa.free(result.stderr);
                }
                if (!result.term.eql(.success)) @panic(result.stdout);
            }
        }
    }
};
test "fuzz incremental debug info" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: CompilationContext =
        try .init(std.testing.environ, std.testing.allocator, arena, std.testing.io);
    defer ctx.deinit();
    try std.testing.fuzz(ctx, CompilationContext.testIncrementalDebugInfo, .{
        .corpus = &.{},
    });
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);
    std.safety.assert(args.skip());
    const input = try std.Io.Dir.cwd().readFileAlloc(init.io, args.next().?, init.gpa, .unlimited);
    defer init.gpa.free(input);
    var smith: std.testing.Smith = .{ .in = input };
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_fw.interface;

    const output_mode = smith.value(std.lang.OutputMode);
    try stdout.print(
        \\#zig {s} {{
        \\
    , .{switch (output_mode) {
        .Exe => "build-exe",
        .Lib => "build-lib",
        .Obj => "build-obj",
    }});

    var mods: [10]struct {
        name: []const u8,
        deps: std.array_hash_map.String(usize),
    } = @splat(.{ .name = "", .deps = .empty });
    const mods_len = smith.valueRangeAtMost(u32, 1, mods.len);
    for (0.., mods[0..mods_len]) |mod_index, *mod| {
        const parent_mod_index: usize =
            if (mod_index > 0) smith.valueRangeLessThan(u32, 0, @intCast(mod_index)) else 0;

        var name: [8]u8 = undefined;
        mod.name = try arena.dupe(u8, name[0..smith.sliceWeighted(&name, &.{
            .rangeAtMost(u32, 1, name.len, 1),
        }, &.{
            .rangeAtMost(u8, '!', '~', 1),
        })]);
        for (0.., mods[parent_mod_index..mod_index]) |dep_index, *dep_mod|
            if (dep_index == 0 or smith.boolWeighted(3, 1))
                try dep_mod.deps.put(arena, try arena.dupe(u8, name[0..smith.sliceWeighted(&name, &.{
                    .rangeAtMost(u32, 1, name.len, 1),
                }, &.{
                    .rangeAtMost(u8, '!', '~', 1),
                })]), mod_index);

        if (smith.eos()) break;
    }
    for (mods[0..mods_len], 'a'..) |*mod, stem| {
        for (mod.deps.keys(), mod.deps.values()) |dep_name, dep_mod_index|
            try stdout.print("--dep {s}={s} ", .{ dep_name, mods[dep_mod_index].name });
        try stdout.print(
            \\-M{s}={c}.zig
            \\
        , .{ mod.name, @as(u8, @intCast(stem)) });
    }
    try stdout.writeAll(
        \\#}
        \\
        \\
    );

    var file_exists: std.bit_set.Static(26) = .empty;
    while (!smith.eos()) {
        for (0.., 'a'..'z' + 1) |file_index, stem| {
            if (file_index < mods_len or smith.boolWeighted(5, 1)) {
                const token_smith: std.zig.TokenSmith = .gen(&smith);
                try stdout.print(
                    \\#write {c}.zig {{
                    \\{s}
                    \\#}}
                    \\
                , .{ @as(u8, @intCast(stem)), token_smith.source() });
                file_exists.set(file_index);
            } else if (file_exists.isSet(file_index)) {
                try stdout.print(
                    \\#delete {c}.zig
                    \\
                , .{@as(u8, @intCast(stem))});
                file_exists.unset(file_index);
            }
        }
        try stdout.writeAll(
            \\#update
            \\#check errors
            \\
        );
    }

    try stdout.flush();
}
