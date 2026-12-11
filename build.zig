const std = @import("std");

pub const ComponentOptions = struct {
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    /// A self-contained WIT file with a single world.
    wit: std.Build.LazyPath,
    optimize: std.builtin.OptimizeMode = .ReleaseSmall,
    imports: []const std.Build.Module.Import = &.{},
};

pub const Component = struct {
    module: *std.Build.Module,
    output: std.Build.LazyPath,
    install: *std.Build.Step.InstallFile,
};

/// Builds and installs `<name>.wasm` in the install prefix.
/// The root module can import `wit` for application bindings and `p3` for WASI.
pub fn addComponent(b: *std.Build, dep: *std.Build.Dependency, options: ComponentOptions) Component {
    const component = componentFrom(b, dep.builder, options);
    b.getInstallStep().dependOn(&component.install.step);
    return component;
}

fn componentFrom(b: *std.Build, package: *std.Build, options: ComponentOptions) Component {
    const wasm = target(b);
    const runtime = package.createModule(.{
        .root_source_file = package.path("src/root.zig"),
        .target = wasm,
        .optimize = options.optimize,
    });

    const dump = b.addSystemCommand(&.{ "wasm-tools", "component", "wit", "--json" });
    dump.addFileArg(options.wit);
    const generate = b.addRunArtifact(generator(b, package));
    generate.addFileArg(dump.captureStdOut(.{}));
    const generated = generate.addOutputDirectoryArg("bindings");
    generate.addArgs(&.{ "wit", "p3" });
    const wit = b.createModule(.{
        .root_source_file = generated.path(b, "wit.zig"),
        .target = wasm,
        .optimize = options.optimize,
    });
    wit.addImport("p3", runtime);
    const root = b.createModule(.{
        .root_source_file = options.root_source_file,
        .target = wasm,
        .optimize = options.optimize,
        .imports = options.imports,
    });
    root.addImport("p3", runtime);
    root.addImport("wit", wit);

    const core = b.addExecutable(.{ .name = options.name, .root_module = root });
    core.entry = .disabled;
    core.rdynamic = true;
    core.wasi_exec_model = .reactor;

    const app = embed(b, options.wit, core.getEmittedBin());
    const embedded = embed(b, package.path("src/bindings/wasi/wasi.wit"), app);
    const new = b.addSystemCommand(&.{ "wasm-tools", "component", "new", "--adapt" });
    new.addPrefixedFileArg("wasi_snapshot_preview1=", package.path("adapter/preview1.wat"));
    new.addFileArg(embedded);
    new.addArg("-o");
    const name = b.fmt("{s}.wasm", .{options.name});
    const output = new.addOutputFileArg(name);
    const install = b.addInstallFile(output, name);
    return .{ .module = root, .output = output, .install = install };
}

fn embed(b: *std.Build, wit: std.Build.LazyPath, wasm: std.Build.LazyPath) std.Build.LazyPath {
    const cmd = b.addSystemCommand(&.{ "wasm-tools", "component", "embed" });
    cmd.addFileArg(wit);
    cmd.addFileArg(wasm);
    cmd.addArg("-o");
    return cmd.addOutputFileArg("embedded.wasm");
}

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
    const counter = componentFrom(b, b, .{
        .name = "counter",
        .root_source_file = b.path("examples/counter.zig"),
        .wit = b.path("examples/counter.wit"),
    });
    b.getInstallStep().dependOn(&counter.install.step);

    const imports = componentFrom(b, b, .{
        .name = "imports",
        .root_source_file = b.path("tools/testdata/imports.zig"),
        .wit = b.path("tools/testdata/imports.wit"),
        .optimize = .ReleaseSafe,
    });
    const test_step = b.step("test", "Run native tests and validate the components");
    for ([_]Component{ counter, imports }) |component| {
        const validate = b.addSystemCommand(&.{ "wasm-tools", "validate" });
        validate.addFileArg(component.output);
        test_step.dependOn(&validate.step);
    }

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
