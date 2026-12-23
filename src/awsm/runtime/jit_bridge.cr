require "awsm-jit"

module Awsm::Runtime
  module BytecodeCompiler
    def self.compile(func : Store::WasmFunction) : CompiledFunction?
      compile(func.type, func.code, func.locals)
    end
  end

  module JIT::Engine
    # Per-call state passed via `JitContext#helper_data` when a JIT function invokes
    # `FlatOpKind::RuntimeHelper` for store/host/bulk-memory/table/unary-FP ops.
    class RuntimeHelperState
      getter store : Store
      getter memory_addrs : Array(UInt32)?
      getter table_addrs : Array(UInt32)?
      getter function_addrs : Array(UInt32)?
      getter limits : ExecutionLimits
      getter helper_ops : Array(AST::Instruction)
      getter current_module : AST::Module?
      property pending_error : Exception? = nil

      def initialize(
        @store : Store,
        @memory_addrs : Array(UInt32)?,
        @table_addrs : Array(UInt32)?,
        @function_addrs : Array(UInt32)?,
        @limits : ExecutionLimits,
        @helper_ops : Array(AST::Instruction),
        @current_module : AST::Module? = nil,
      )
      end
    end

    # C-ABI trampoline called directly from AArch64/x86_64 JIT machine code for `RuntimeHelper`.
    JIT_HELPER_TRAMPOLINE = ->(ctx : Pointer(JitContext), op_idx : UInt32) : Nil {
      state_ptr = ctx.value.helper_data
      if state_ptr.null?
        ctx.value.trap_code = TrapCode::RuntimeHelperTrap.value
        return
      end
      state = Box(RuntimeHelperState).unbox(state_ptr)
      instr = state.helper_ops[op_idx]
      begin
        execute_runtime_helper(ctx, state, instr)
      rescue ex : Exception
        state.pending_error = ex
        ctx.value.trap_code = TrapCode::RuntimeHelperTrap.value
      end
      nil
    }

    private def self.pop_u64(ctx : Pointer(JitContext)) : UInt64
      sp = ctx.value.stack_ptr - 1
      ctx.value.stack_ptr = sp
      sp.value
    end

    private def self.push_u64(ctx : Pointer(JitContext), v : UInt64) : Nil
      sp = ctx.value.stack_ptr
      sp.value = v
      ctx.value.stack_ptr = sp + 1
    end

    private def self.execute_runtime_helper(ctx : Pointer(JitContext), state : RuntimeHelperState, instr : AST::Instruction) : Nil
      case instr
      when AST::MemorySizeGrowInstruction
        addrs = state.memory_addrs
        mem = state.store.memory(addrs ? addrs[instr.mem_idx] : instr.mem_idx)
        if instr.opcode.memory_size?
          push_u64(ctx, mem.size.to_u64)
        else # memory.grow
          delta = pop_u64(ctx).to_u32!
          if max_pages = state.limits.max_memory_pages
            if mem.size.to_u64 + delta.to_u64 > max_pages.to_u64
              push_u64(ctx, (-1_i32).unsafe_as(UInt32).to_u64)
              return
            end
          end
          old_size = mem.grow(delta)
          if instr.mem_idx == 0_u32
            ctx.value.mem_base = mem.unsafe_data_ptr
            ctx.value.mem_size = mem.byte_size
          end
          push_u64(ctx, old_size.unsafe_as(UInt32).to_u64)
        end
      when AST::MemoryCopyInstruction
        n = pop_u64(ctx).to_u32!
        src = pop_u64(ctx).to_u32!
        dst = pop_u64(ctx).to_u32!
        addrs = state.memory_addrs
        dst_mem = state.store.memory(addrs ? addrs[instr.dest_mem] : instr.dest_mem)
        src_mem = state.store.memory(addrs ? addrs[instr.src_mem] : instr.src_mem)
        if src.to_u64 + n.to_u64 > src_mem.byte_size || dst.to_u64 + n.to_u64 > dst_mem.byte_size
          raise Error::MemoryAccessOutOfBounds.new(dst, n, dst_mem.byte_size.to_u32)
        end
        (dst_mem.unsafe_data_ptr + dst).move_from(src_mem.unsafe_data_ptr + src, n) if n > 0
      when AST::MemoryFillInstruction
        n = pop_u64(ctx).to_u32!
        val = (pop_u64(ctx).to_u32! & 0xFF_u32).to_u8
        dst = pop_u64(ctx).to_u32!
        addrs = state.memory_addrs
        mem = state.store.memory(addrs ? addrs[instr.mem_idx] : instr.mem_idx)
        if dst.to_u64 + n.to_u64 > mem.byte_size
          raise Error::MemoryAccessOutOfBounds.new(dst, n, mem.byte_size.to_u32)
        end
        Slice.new(mem.unsafe_data_ptr + dst, n).fill(val) if n > 0
      when AST::SimpleInstruction
        case instr.opcode
        when .i32_popcnt?
          push_u64(ctx, pop_u64(ctx).to_u32!.popcount.to_u64)
        when .i64_popcnt?
          push_u64(ctx, pop_u64(ctx).popcount.to_u64)
        when .f32_abs?
          push_u64(ctx, (pop_u64(ctx).to_u32! & 0x7FFF_FFFF_u32).to_u64)
        when .f32_neg?
          push_u64(ctx, (pop_u64(ctx).to_u32! ^ 0x8000_0000_u32).to_u64)
        when .f32_sqrt?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          push_u64(ctx, Math.sqrt(v).unsafe_as(UInt32).to_u64)
        when .f32_ceil?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          push_u64(ctx, v.ceil.unsafe_as(UInt32).to_u64)
        when .f32_floor?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          push_u64(ctx, v.floor.unsafe_as(UInt32).to_u64)
        when .f32_trunc?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          push_u64(ctx, v.trunc.unsafe_as(UInt32).to_u64)
        when .f32_nearest?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          push_u64(ctx, v.round_even.unsafe_as(UInt32).to_u64)
        when .f64_abs?
          push_u64(ctx, pop_u64(ctx) & 0x7FFF_FFFF_FFFF_FFFF_u64)
        when .f64_neg?
          push_u64(ctx, pop_u64(ctx) ^ 0x8000_0000_0000_0000_u64)
        when .f64_sqrt?
          v = pop_u64(ctx).unsafe_as(Float64)
          push_u64(ctx, Math.sqrt(v).unsafe_as(UInt64))
        when .f64_ceil?
          v = pop_u64(ctx).unsafe_as(Float64)
          push_u64(ctx, v.ceil.unsafe_as(UInt64))
        when .f64_floor?
          v = pop_u64(ctx).unsafe_as(Float64)
          push_u64(ctx, v.floor.unsafe_as(UInt64))
        when .f64_trunc?
          v = pop_u64(ctx).unsafe_as(Float64)
          push_u64(ctx, v.trunc.unsafe_as(UInt64))
        when .f64_nearest?
          v = pop_u64(ctx).unsafe_as(Float64)
          push_u64(ctx, v.round_even.unsafe_as(UInt64))
        when .f64_min?
          b = pop_u64(ctx).unsafe_as(Float64); a = pop_u64(ctx).unsafe_as(Float64)
          res = if a.nan? || b.nan?
                  Float64::NAN
                elsif a == 0.0 && b == 0.0
                  (a.unsafe_as(UInt64) | b.unsafe_as(UInt64)).unsafe_as(Float64)
                else
                  a < b ? a : b
                end
          push_u64(ctx, res.unsafe_as(UInt64))
        when .f64_max?
          b = pop_u64(ctx).unsafe_as(Float64); a = pop_u64(ctx).unsafe_as(Float64)
          res = if a.nan? || b.nan?
                  Float64::NAN
                elsif a == 0.0 && b == 0.0
                  (a.unsafe_as(UInt64) & b.unsafe_as(UInt64)).unsafe_as(Float64)
                else
                  a > b ? a : b
                end
          push_u64(ctx, res.unsafe_as(UInt64))
        when .f64_copysign?
          b = pop_u64(ctx); a = pop_u64(ctx)
          push_u64(ctx, (a & 0x7FFF_FFFF_FFFF_FFFF_u64) | (b & 0x8000_0000_0000_0000_u64))
        when .f32_copysign?
          b = pop_u64(ctx).to_u32!; a = pop_u64(ctx).to_u32!
          push_u64(ctx, ((a & 0x7FFF_FFFF_u32) | (b & 0x8000_0000_u32)).to_u64)
        when .i32_trunc_f64_s?
          v = pop_u64(ctx).unsafe_as(Float64)
          raise Error::InvalidConversion.new("f64", "i32") if v.nan?
          raise Error::IntegerOverflow.new("i32.trunc_f64_s") if v.infinite? || v >= 2147483648.0 || v <= -2147483649.0
          push_u64(ctx, v.trunc.to_i32.unsafe_as(UInt32).to_u64)
        when .i32_trunc_f64_u?
          v = pop_u64(ctx).unsafe_as(Float64)
          raise Error::InvalidConversion.new("f64", "u32") if v.nan?
          raise Error::IntegerOverflow.new("i32.trunc_f64_u") if v.infinite? || v >= 4294967296.0 || v <= -1.0
          push_u64(ctx, v.trunc.to_u32.to_u64)
        when .i32_trunc_f32_s?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          raise Error::InvalidConversion.new("f32", "i32") if v.nan?
          raise Error::IntegerOverflow.new("i32.trunc_f32_s") if v.infinite? || v >= 2147483648.0_f32 || v < -2147483648.0_f32
          push_u64(ctx, v.trunc.to_i32.unsafe_as(UInt32).to_u64)
        when .i32_trunc_f32_u?
          v = pop_u64(ctx).to_u32!.unsafe_as(Float32)
          raise Error::InvalidConversion.new("f32", "u32") if v.nan?
          raise Error::IntegerOverflow.new("i32.trunc_f32_u") if v.infinite? || v >= 4294967296.0_f32 || v <= -1.0_f32
          push_u64(ctx, v.trunc.to_u32.to_u64)
        else
          raise Error::RuntimeError.new("Unsupported JIT helper opcode: #{instr.opcode}")
        end
      else
        raise Error::RuntimeError.new("Unsupported JIT helper instruction: #{instr.class}")
      end
    end

    # Store-aware convenience overload used by `awsm-runtime`.
    # Syncs scalar module globals (`i32`/`i64`/`f32`/`f64`), threads native JIT gas metering,
    # and wires the RuntimeHelper trampoline for store/host/bulk-memory/FP-unary ops.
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
      gas_used_out : Pointer(UInt64) = Pointer(UInt64).null,
      helper_ops : Array(AST::Instruction)? = nil,
      table_addrs : Array(UInt32)? = nil,
      function_addrs : Array(UInt32)? = nil,
      current_module : AST::Module? = nil,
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
      gas_limit = limits.max_instructions || UInt64::MAX

      helper_state : RuntimeHelperState? = nil
      helper_fn = Pointer(Void).null
      helper_data = Pointer(Void).null
      if hops = helper_ops
        unless hops.empty?
          hs = RuntimeHelperState.new(store, memory_addrs, table_addrs, function_addrs, limits, hops, current_module)
          helper_state = hs
          helper_fn = JIT_HELPER_TRAMPOLINE.pointer
          helper_data = Box.box(hs)
        end
      end

      g_addrs = global_addrs
      begin
        if g_addrs && !g_addrs.empty?
          gcount = g_addrs.size
          if gcount <= 32
            gbuf = uninitialized StaticArray(UInt64, 32)
            sync_globals_in(store, g_addrs, gbuf.to_unsafe, gcount)
            begin
              return run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, gbuf.to_unsafe, gcount.to_u32, gas_limit, gas_used_out, helper_fn, helper_data)
            ensure
              sync_globals_out(store, g_addrs, gbuf.to_unsafe, gcount)
            end
          else
            gbuf_slice = Slice(UInt64).new(gcount, 0_u64)
            sync_globals_in(store, g_addrs, gbuf_slice.to_unsafe, gcount)
            begin
              return run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, gbuf_slice.to_unsafe, gcount.to_u32, gas_limit, gas_used_out, helper_fn, helper_data)
            ensure
              sync_globals_out(store, g_addrs, gbuf_slice.to_unsafe, gcount)
            end
          end
        end

        run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, Pointer(UInt64).null, 0_u32, gas_limit, gas_used_out, helper_fn, helper_data)
      rescue ex : Error::RuntimeError
        if (hs = helper_state) && (err = hs.pending_error)
          raise err
        end
        raise ex
      end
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
