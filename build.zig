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

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run native tests");
    for ([_][]const u8{"tools/gen.zig"}) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const gen = generator(b, b);
    const fixtures = b.addRunArtifact(gen);
    fixtures.addFileArg(b.path("tools/testdata/demo.json"));
    fixtures.addArg("tools/testdata/expected");
    fixtures.setCwd(b.path("."));
    fixtures.has_side_effects = true;
    b.step("fixtures", "Refresh generator snapshots").dependOn(&fixtures.step);
}
