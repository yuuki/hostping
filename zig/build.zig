const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // What hostping_version() returns. The Makefile passes the VERSION it
    // stamps into the Go binaries; "devel" is internal/buildinfo's name for an
    // unstamped build.
    const version_option = b.option([]const u8, "version", "Build version reported by hostping_version()") orelse "";
    const version = if (version_option.len == 0) "devel" else version_option;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);

    // An explicit x86_64 target (cross-compiling from the aarch64 Apple
    // Silicon container, or pinning the glibc version as the release build
    // does) does not search the host's system paths, so point it at the
    // Debian multiarch paths for libibverbs.
    const cross_x86_64_linux = target.result.os.tag == .linux and
        target.result.cpu.arch == .x86_64 and !target.query.isNative();

    // Debug builds for x86_64 default to Zig's self-hosted backend, whose
    // assembler lacks the non-temporal store in src/memwarm.zig (movnti), so
    // always use LLVM there, as release builds already do.
    const use_llvm: ?bool = if (target.result.cpu.arch == .x86_64) true else null;

    // Zig 0.17 removed @cImport, so C headers are translated here and
    // imported by module name. The built-in TranslateC step is deprecated in
    // favour of the external translate-c package, but it needs no package
    // fetch, which keeps offline builds working.
    //
    // The public C ABI header, compared against the Zig extern structs at
    // compile time in src/abi.zig. Target-independent: it is our own header.
    const hostping_h = b.addTranslateC(.{
        .root_source_file = b.path("../include/hostping.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    const probe = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // Also linkable into a position-independent executable.
        .pic = true,
    });
    probe.addImport("hostping_h", hostping_h);
    probe.addOptions("build_options", build_options);
    if (target.result.os.tag == .linux) {
        const verbs_c = b.addTranslateC(.{
            .root_source_file = b.path("src/verbs_c.h"),
            .target = target,
            .optimize = optimize,
        });
        if (cross_x86_64_linux) {
            verbs_c.addSystemIncludePath(.{ .cwd_relative = "/usr/include" });
            probe.addLibraryPath(.{ .cwd_relative = "/usr/lib/x86_64-linux-gnu" });
        }
        probe.addImport("verbs_c", verbs_c.createModule());
        probe.linkSystemLibrary("ibverbs", .{});
    }

    // Static, so that hostping and hostpingctl cannot run with probe code from
    // another build. It carries compiler-rt because the system linker that cgo
    // uses has no Zig runtime to offer.
    const lib = b.addLibrary(.{
        .name = "hostping_probe",
        .linkage = .static,
        .root_module = probe,
        .use_llvm = use_llvm,
    });
    lib.bundle_compiler_rt = true;
    b.installArtifact(lib);

    // go does not track the content of the archive that cgo links, so it would
    // reuse a binary with the old probe code. A C file holding the archive's
    // hash, compiled into internal/zigprobe, makes every go build and go test
    // that follows link again when the archive changed.
    const stamp_tool = b.addExecutable(.{
        .name = "probestamp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/probestamp.zig"),
            .target = b.graph.host,
        }),
    });
    const stamp = b.addRunArtifact(stamp_tool);
    stamp.addFileArg(lib.getEmittedBin());
    const stamp_c = stamp.addOutputFileArg("probe_stamp.c");
    const update_stamp = b.addUpdateSourceFiles();
    update_stamp.addCopyFileToSource(stamp_c, "../internal/zigprobe/probe_stamp.c");
    b.getInstallStep().dependOn(&update_stamp.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("hostping_h", hostping_h);
    test_mod.addAnonymousImport("collective_round.ndjson", .{
        .root_source_file = b.path("../specs/traces/collective_round.ndjson"),
    });
    const tests = b.addTest(.{ .root_module = test_mod, .use_llvm = use_llvm });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_tests.step);

    // Rounds of the collective stress for the formal model in ../specs, on
    // standard output: zig build rounds [-- <number> <seed>].
    const rounds = b.addExecutable(.{
        .name = "round_trace",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/round_trace.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = use_llvm,
    });
    const run_rounds = b.addRunArtifact(rounds);
    run_rounds.addPassthruArgs();
    b.step("rounds", "Record rounds of the collective stress").dependOn(&run_rounds.step);
}
