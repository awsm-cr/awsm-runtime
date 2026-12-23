# awsm-runtime

[![CI](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml)

Core **WebAssembly 3.0 execution engine** in pure Crystal. `awsm-runtime` provides the `Store`, `Memory`, `Table`, `Global`, `GCHeap`, `Linker`, `ModuleInstance`, `ExecutionLimits`, unboxed-stack `FlatVM`, full AST/SIMD/Wasm 3.0 executors, and automatic multi-tier native JIT execution via [`awsm-jit`](https://github.com/awsm-cr/awsm-jit).

Use `awsm-runtime` (paired with `awsm-wasm` and `awsm-validator`) when you want a fast, sandboxed, Fiber-friendly WebAssembly compute runtime without pulling in WASI, Component Model, or text parsers.

## Features & Capabilities

- **Multi-Tier Execution**:
  - Automatically promotes hot scalar functions to native machine code via `awsm-jit` (`Tier::Baseline` → `Tier::Optimized` with register allocation)
  - Fast unboxed `UInt64`-stack `FlatVM` for bytecode execution and non-JIT architectures
  - Complete AST fallback for SIMD, WasmGC, Exception Handling, tables, and multi-memory
- **Full WebAssembly 3.0 Core Coverage**:
  - 128-bit SIMD (`0xFD`) and Relaxed SIMD (`0x100..0x113`) via `SimdExecutor`
  - WasmGC (`0xFB`): `GCHeap` with structs, arrays, `i31`, runtime subtyping & casts (`ref.test`, `ref.cast`, `br_on_cast`)
  - Exception Handling (`tag`, `throw`, `throw_ref`, `try_table`)
  - Tail Calls (`return_call`, `return_call_indirect`, `return_call_ref`) in O(1) stack space
  - Typed Function References, Multi-Memory, Memory64, Bulk Memory, Reference Types, and Extended Constant Expressions
- **Resource & Sandbox Limits (`ExecutionLimits`)**:
  - Configurable `max_call_depth`, `max_memory_pages`, `max_table_elements`, and instruction/fuel budgets
- **Crystal Fiber Integration**:
  - Host functions can freely perform blocking Crystal I/O, spawn Fibers, and communicate over `Channel`s without stalling the scheduler

## Installation

Add `awsm-runtime` to your `shard.yml`:

```yaml
dependencies:
  awsm-runtime:
    github: awsm-cr/awsm-runtime
```

Run `shards install`.

## Usage

```crystal
require "awsm-runtime"
require "awsm-wasm"

mod = Awsm::Binary::Parser.parse(File.read("math.wasm").to_slice)
store = Awsm::Runtime::Store.new
linker = Awsm::Runtime::Linker.new

# Optionally register host imports
linker.define_func_i32("env", "log") do |val|
  puts "Guest logged: #{val}"
  nil
end

limits = Awsm::Runtime::ExecutionLimits.new(max_call_depth: 512_u32)
instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker, limits)

results = instance.call("fib", [Awsm::Runtime::Value.i32(25)])
puts "fib(25) = #{results[0].as_i32}" # => 75025
```

## Development & Testing

```bash
crystal spec
crystal spec -Dmt
crystal tool format --check
```

## License

MIT — see [LICENSE](LICENSE).
