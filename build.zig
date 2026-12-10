const std = @import("std");

fn generator(b: *std.Build, package: *std.Build) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "wit-zig",
        .root_module = b.createModule(.{
            .root_source_file = package.path("tools/gen.zig"),
            .target = b.graph.host,
        }),
    });
}

pub fn target(b: *std.Build) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
}

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run native tests");
    for ([_][]const u8{ "src/root.zig", "tools/gen.zig" }) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const check = b.addObject(.{
        .name = "check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/check.zig"),
            .target = target(b),
            .optimize = .ReleaseSmall,
        }),
    });
    b.step("check", "Compile every WASI binding").dependOn(&check.step);

    const gen = generator(b, b);
    const fixtures = b.addRunArtifact(gen);
    fixtures.addFileArg(b.path("tools/testdata/demo.json"));
    fixtures.addArg("tools/testdata/expected");
    fixtures.setCwd(b.path("."));
    fixtures.has_side_effects = true;
    b.step("fixtures", "Refresh generator snapshots").dependOn(&fixtures.step);

    const dump = b.addSystemCommand(&.{ "wasm-tools", "component", "wit", "--json" });
    dump.addDirectoryArg(b.path("wasi"));
    dump.has_side_effects = true;
    const bindings = b.addRunArtifact(gen);
    bindings.addFileArg(dump.captureStdOut(.{}));
    bindings.addArgs(&.{ "src/bindings", "wasi", "../../runtime/abi.zig" });
    bindings.setCwd(b.path("."));
    bindings.has_side_effects = true;

    const merge = b.addSystemCommand(&.{ "wasm-tools", "component", "wit", "-o", "src/bindings/wasi/wasi.wit" });
    merge.addDirectoryArg(b.path("wasi"));
    merge.setCwd(b.path("."));
    merge.has_side_effects = true;
    merge.step.dependOn(&bindings.step);

    const license = b.addUpdateSourceFiles();
    license.addCopyFileToSource(b.path("wasi/LICENSE.md"), "src/bindings/wasi/LICENSE.md");
    license.step.dependOn(&bindings.step);
    const fmt = b.addFmt(.{ .paths = &.{b.path("src/bindings")} });
    fmt.step.dependOn(&merge.step);
    fmt.step.dependOn(&license.step);
    b.step("gen", "Regenerate WASI Preview 3 bindings").dependOn(&fmt.step);
}
