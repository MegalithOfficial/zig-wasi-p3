# zig-wasi-p3

WASI Preview 3 support for Zig. `addComponent` generates Zig bindings from WIT and builds a WebAssembly component. The [adapter](src/runtime/preview1.zig) handles the Preview 1 calls made by Zig's standard library.

## Building the example

The example uses Zig 0.17.1 and [wasm-tools](https://github.com/bytecodealliance/wasm-tools) 1.259.0.

```sh
zig build
wasm-tools component wit zig-out/counter.wasm
```

`counter.wasm` is a reactor with a single [export](examples/counter.wit). In a host with WASI 0.3.0 and async component support, calling `increment(41)` prints `increment(41)` to stderr and returns `42` after a one-millisecond timer fires.

## Use it in a project

```sh
zig fetch --save git+https://github.com/MegalithOfficial/zig-wasi-p3.git
```

Place [counter.zig](examples/counter.zig) and [counter.wit](examples/counter.wit) next to this `build.zig`.

```zig
const std = @import("std");
const p3 = @import("zig_wasi_p3");

pub fn build(b: *std.Build) void {
    _ = p3.addComponent(b, b.dependency("zig_wasi_p3", .{}), .{
        .name = "counter",
        .root_source_file = b.path("counter.zig"),
        .wit = b.path("counter.wit"),
    });
}
```

Run `zig build` to produce `zig-out/counter.wasm`. The WIT file must be self-contained and define one world. Import `wit` for the generated bindings and `p3` for the WASI interfaces and `p3.io()`.

Declare exports that may suspend as `async func`. In the counter example, `p3.drain()` waits for the timer and runs its continuation. Wasmtime traps if a synchronous export tries to suspend.

Copy slices you need after the call returns. To retain a resource across calls, use `keep()` and release it with `deinit()` when you are done.

## Development

See [Contributing](CONTRIBUTING.md) for generator changes and runtime tests.

```sh
zig build test   # Run the tests and validate both components
zig build check  # Compile every WASI binding
zig build gen    # Regenerate the bindings from wasi/
```

## License

You can use zig-wasi-p3 under either the [MIT License](LICENSE-MIT) or the [Apache License 2.0](LICENSE-APACHE). The [WASI definitions](wasi/LICENSE.md) and [generated WASI bindings](src/bindings/wasi/LICENSE.md) have separate terms.
