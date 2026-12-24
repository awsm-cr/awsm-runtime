# awsm-runtime

> [!WARNING]
> **Experimental.** The latest release does **not** pass the full WebAssembly 3.0 testsuite, and has known memory-safety bugs. **Do not run untrusted WebAssembly with it.** Progress is tracked by the [conformance suite](https://github.com/awsm-cr/awsm/tree/main/conformance).

[![CI](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml)

Core **100% JIT-only WebAssembly 3.0 execution engine** in pure Crystal. `awsm-runtime` provides the `Store`, `Memory`, `Table`, `Global`, `GCHeap`, `Linker`, `ModuleInstance`, `ExecutionLimits`, and automatic multi-tier native JIT execution via [`awsm-jit`](https://github.com/awsm-cr/awsm-jit) — with **no interpreter loop**.

Use `awsm-runtime` (paired with `awsm-wasm` and `awsm-validator`) when you want a fast, sandboxed, Fiber-friendly WebAssembly compute runtime without pulling in WASI, Component Model, or text parsers.

## Features & Capabilities

- **100% Tiered JIT Execution (Zero Interpreter)**:
  - Compiles every function on call 1 at `Tier::Baseline` for fast startup, then automatically re-optimizes hot functions to `Tier::Optimized` (peephole optimizer, fused super-instructions, GPR/FP register allocation, typed Top-of-Stack register caching, and cross-function native calls)
  - Optional **native JIT gas metering** (`ExecutionLimits#max_instructions`) — emits zero gas instructions when unlimited, and enforces exact instruction budgets with `GasExhausted` bailouts when enabled
  - Native `RuntimeHelper` trampoline seamlessly handles host imports, `call_indirect`, `call_ref`, `memory.grow/copy/fill`, multi-memory, WasmGC, SIMD, and Exception Handling right from JIT machine code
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
