# Contributing

Use Zig 0.17.1 and wasm-tools 1.259.0 to match CI. Start with the [counter example](examples/counter.zig) if you need a small component to reproduce a bug.

```sh
zig fmt --check build.zig build.zig.zon src tools examples
zig build test
zig build check
typos
```

`zig build test` runs the native tests and validates two components. `zig build check` also compiles the WASI bindings the examples never call. Neither command runs the components in a host. If you fix a trap, include the host version and the call that used to trap in your pull request.

## Changing the generator

Edit [tools/gen.zig](tools/gen.zig). To cover a new WIT construct, add a small case to [demo.wit](tools/testdata/wit/demo.wit), then refresh the input, snapshots and WASI bindings.

```sh
wasm-tools component wit tools/testdata/wit --json > tools/testdata/demo.json
zig build fixtures
zig build gen
git status --short
```

Review the generated diff and include any new files in the same commit. Run the tests again after regenerating.

## Reporting bugs

Include the revision, the command you ran and the first error. If a component fails to load, attach the output of `wasm-tools component wit path/to/component.wasm` so we can see the imports and exports the host received.
