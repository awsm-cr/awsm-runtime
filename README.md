# awsm-runtime

[![CI](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml)

Core WebAssembly 3.0 execution engine for Crystal — `Store`, `Memory` (32-bit & Memory64), `GCHeap` (WasmGC), `Linker`, `ModuleInstance`, `FlatVM`, SIMD & Relaxed SIMD executors, Exception Handling, Tail Calls, `ExecutionLimits`, and automatic multi-tier native JIT via [`awsm-jit`](https://github.com/awsm-cr/awsm-jit).

Part of the [`awsm-cr`](https://github.com/awsm-cr) ecosystem.

## Installation

```yaml
dependencies:
  awsm-runtime:
    github: awsm-cr/awsm-runtime
```

## Usage

```crystal
require "awsm-runtime"
require "awsm-wasm"

mod = Awsm::Binary::Parser.parse(File.read("module.wasm").to_slice)
store = Awsm::Runtime::Store.new
linker = Awsm::Runtime::Linker.new
instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

result = instance.call("add", [Awsm::Runtime::Value.i32(20), Awsm::Runtime::Value.i32(22)])
puts result[0].as_i32 # => 42
```

## License

MIT — see [LICENSE](LICENSE).
