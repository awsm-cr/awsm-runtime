require "awsm-jit"

module Awsm::Runtime
  module BytecodeCompiler
    def self.compile(func : Store::WasmFunction) : CompiledFunction?
      compile(func.type, func.code, func.locals)
    end
  end

  module JIT::Engine
    # Store-aware convenience overload used by `awsm-runtime`.
    # Syncs scalar module globals (`i32`/`i64`/`f32`/`f64`) into a flat buffer for
    # native `global.get`/`global.set` execution and writes mutable globals back on exit.
    def self.run(
      jit_fn : CompiledJitFunction,
      args : Array(Value),
      store : Store,
      memory_addrs : Array(UInt32)?,
      limits : ExecutionLimits,
      config : JitConfig = JitConfig.default,
      func_table : Pointer(Pointer(Void)) = Pointer(Pointer(Void)).null,
      func_table_size : UInt32 = 0_u32,
      global_addrs : Array(UInt32)? = nil,
    ) : Array(Value)?
      mem0 : Memory? = if addrs = memory_addrs
        addrs.empty? ? nil : store.memory(addrs[0])
      else
        nil
      end
      return nil if mem0 && mem0.memory64?

      mem_base = mem0 ? mem0.unsafe_data_ptr : Pointer(UInt8).null
      mem_size = mem0 ? mem0.byte_size : 0_u64
      max_depth = limits.max_call_depth.try(&.to_i32) || 1024

      # Sync scalar globals if the module defines any
      g_addrs = global_addrs
      if g_addrs && !g_addrs.empty?
        gcount = g_addrs.size
        # Stack-allocate for <= 32 globals (zero heap allocation!)
        if gcount <= 32
          gbuf = uninitialized StaticArray(UInt64, 32)
          sync_globals_in(store, g_addrs, gbuf.to_unsafe, gcount)
          begin
            return run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, gbuf.to_unsafe, gcount.to_u32)
          ensure
            sync_globals_out(store, g_addrs, gbuf.to_unsafe, gcount)
          end
        else
          gbuf_slice = Slice(UInt64).new(gcount, 0_u64)
          sync_globals_in(store, g_addrs, gbuf_slice.to_unsafe, gcount)
          begin
            return run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, gbuf_slice.to_unsafe, gcount.to_u32)
          ensure
            sync_globals_out(store, g_addrs, gbuf_slice.to_unsafe, gcount)
          end
        end
      end

      run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size)
    end

    @[AlwaysInline]
    private def self.sync_globals_in(store : Store, addrs : Array(UInt32), buf : Pointer(UInt64), count : Int32) : Nil
      i = 0
      while i < count
        v = store.global(addrs.unsafe_fetch(i)).get
        buf[i] = case v.kind
                 when .i32? then v.as_i32.unsafe_as(UInt32).to_u64
                 when .i64? then v.as_i64.unsafe_as(UInt64)
                 when .f32? then v.as_f32.unsafe_as(UInt32).to_u64
                 when .f64? then v.as_f64.unsafe_as(UInt64)
                 else            0_u64
                 end
        i += 1
      end
    end

    @[AlwaysInline]
    private def self.sync_globals_out(store : Store, addrs : Array(UInt32), buf : Pointer(UInt64), count : Int32) : Nil
      i = 0
      while i < count
        g = store.global(addrs.unsafe_fetch(i))
        if g.global_type.mutable
          raw = buf[i]
          val = case g.global_type.value_type
                when .i32? then Value.i32((raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Int32))
                when .i64? then Value.i64(raw.unsafe_as(Int64))
                when .f32? then Value.f32((raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Float32))
                when .f64? then Value.f64(raw.unsafe_as(Float64))
                else            nil
                end
          g.set(val) if val
        end
        i += 1
      end
    end
  end
end
