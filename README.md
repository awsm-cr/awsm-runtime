# awsm-runtime

[![CI](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-runtime/actions/workflows/ci.yml)

Runs WebAssembly 3.0 modules in pure Crystal. All code is compiled to machine code by [`awsm-jit`](https://github.com/awsm-cr/awsm-jit).

This shard links, instantiates and calls modules. For parsing add [`awsm-wasm`](https://github.com/awsm-cr/awsm-wasm) or [`awsm-wat`](https://github.com/awsm-cr/awsm-wat), or use [`awsm`](https://github.com/awsm-cr/awsm), which has everything including WASI.

- Passes the complete [official testsuite](https://github.com/awsm-cr/awsm/tree/main/conformance), which CI runs with every change.
- Limits instructions, work of compiling, stack, memories, tables and garbage collected objects, each and in total for a store.
- Host functions can block: only the calling fiber waits.
- Supports the threads proposal: shared memories, atomic instructions, and waiting for them.
- Garbage collected objects are managed by Crystal's own collector.

It is new and has not had an independent audit: read [SECURITY.md](https://github.com/awsm-cr/awsm/blob/main/SECURITY.md) before you run modules you do not trust.

## Installation

Add this to your `shard.yml` and run `shards install`:

```yaml
dependencies:
  awsm-runtime:
    github: awsm-cr/awsm-runtime
```

## Usage

```crystal
require "awsm-runtime"
require "awsm-wat"

mod = Awsm::Text::Parser.parse(<<-WAT)
  (module
    (import "env" "log" (func $log (param i32)))
    (memory (export "memory") 1)
    (func (export "add") (param i32 i32) (result i32)
      (call $log (local.get 0))
      (i32.add (local.get 0) (local.get 1))))
  WAT

linker = Awsm::Runtime::Linker.new
linker.define("env", "log", ->(value : Int32) { puts "guest: #{value}" })

store = Awsm::Runtime::Store.new
limits = Awsm::Runtime::ExecutionLimits.new(max_instructions: 1_000_000_u64)
instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker, limits)

puts instance.call("add", [Awsm::Value.i32(2), Awsm::Value.i32(3)])[0].as_i32

memory = instance.export?("memory").as(Awsm::Runtime::Memory)
memory.write(0, 42_u32)
```

To create many instances of a module, wrap it in a `CompiledModule` once. Its instances share machine code.

### Threads

A shared memory can be imported by instances in several stores, and these can run at the same time.

A store can be used from any fiber and thread, but only one of them runs in it at a time. The others get their turn when it waits for something in a host function, and now and then while WebAssembly runs. So host functions of one store never run in parallel. To run guests in parallel, give each a store of its own.

Tables, and globals that hold references, belong to the store of the first instance that imports them. Importing them in another store raises `Error::ImportError`, and so do functions and tags. A host function that blocks its thread without letting other fibers run keeps everyone else out of the store.

```crystal
require "awsm-runtime"
require "awsm-wat"

mod = Awsm::Runtime::CompiledModule.new(Awsm::Text::Parser.parse(<<-WAT))
  (module
    (import "env" "memory" (memory 1 1 shared))
    (func (export "count")
      (drop (i32.atomic.rmw.add (i32.const 0) (i32.const 1)))))
  WAT

memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1, 1), shared: true)
threads = Fiber::ExecutionContext::Parallel.new("guests", 4)
done = Channel(Nil).new
8.times do
  threads.spawn do
    linker = Awsm::Runtime::Linker.new
    linker.define("env", "memory", memory)
    Awsm::Runtime::ModuleInstance.new(Awsm::Runtime::Store.new, mod, linker).call("count")
    done.send(nil)
  end
end
8.times { done.receive }
puts memory.read(Int32, 0) # 8
```

`memory.atomic.wait32` and `wait64` only block the fiber. They end when another instance notifies the address, whatever store or thread it is in, after their timeout, or when `Store#interrupt` is called. With `max_instructions`, waiting costs one instruction per nanosecond, so it cannot take forever.

To limit the memory and the compiling of all threads of a program together, make their stores with `Store#sibling`. [`awsm-wasi`](https://github.com/awsm-cr/awsm-wasi#threads) starts threads for programs that use `wasi-threads`.

### Errors

| Raised | When |
| --- | --- |
| `Awsm::Error::ValidationError` | the module is invalid |
| `Awsm::Error::ImportError` | an import is missing or has the wrong type |
| `Awsm::Error::Trap` | the guest traps; `frames` tells where |
| `Awsm::Runtime::GasExhausted` | a call exceeds `max_instructions` |
| `Awsm::Error::WorkLimitExceeded` | instantiating, or compiling a function that is called for the first time, exceeds `max_compile_work` |
| `Awsm::Runtime::Interrupted` | `Store#interrupt` was called, for example after a timeout |
| `Awsm::Runtime::WasmException` | the guest throws and does not catch |

Exceptions raised by host functions pass through the guest unchanged.

## License

MIT, see [LICENSE](LICENSE).
