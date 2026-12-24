require "awsm-jit"

# Core WebAssembly runtime bridge integrating `awsm-runtime` with `awsm-jit`.
#
# ```
# bc = Awsm::Runtime::BytecodeCompiler.compile(wasm_func)
# ```
module Awsm::Runtime
  # Compiles `Store::WasmFunction` AST bodies into flat bytecode for JIT lowering.
  #
  # ```
  # compiled = Awsm::Runtime::BytecodeCompiler.compile(wasm_func)
  # ```
  module BytecodeCompiler
    # Compiles a `Store::WasmFunction` into a `CompiledFunction` bytecode representation.
    #
    # Parameters:
    # - `func`: The WebAssembly function instance to compile
    #
    # Returns a `CompiledFunction`, or `nil` if the function cannot be lowered to flat bytecode.
    #
    # ```
    # compiled = Awsm::Runtime::BytecodeCompiler.compile(wasm_func)
    # ```
    def self.compile(func : Store::WasmFunction) : CompiledFunction?
      compile(func.type, func.code, func.locals)
    end
  end

  # Runtime-aware extensions to the JIT execution engine, providing C-ABI helper
  # trampolines and store-backed invocation overloads.
  #
  # ```
  # results = Awsm::Runtime::JIT::Engine.run(
  #   jit_fn, [Awsm::Value.i32(7)], store, memory_addrs, limits
  # )
  # ```
  module JIT::Engine
    # Per-call runtime context passed via `JitContext#helper_data` whenever JIT-compiled
    # machine code invokes a `FlatOpKind::RuntimeHelper`, `TryPush`/`TryPop`, or a
    # host/external function call.
    #
    # Holds references to the `Store`, module address tables, execution limits, side-table
    # AST helper ops, active `try_table` stack, and a boxed-value arena for non-scalar
    # WebAssembly values (`v128`, references, GC objects).
    #
    # ```
    # state = Awsm::Runtime::JIT::Engine::RuntimeHelperState.new(
    #   store, memory_addrs, table_addrs, function_addrs, tag_addrs,
    #   Awsm::Runtime::ExecutionLimits.default, [] of Awsm::AST::Instruction
    # )
    # raw = state.box_value(Awsm::Value.i32(42))
    # state.unbox_value(raw, Awsm::Types::ValueType::I32).as_i32 # => 42
    # ```
    # :nodoc:
    private class RuntimeHelperState
      # Runtime store owning memories, tables, functions, globals, tags, and GC objects.
      getter store : Store

      # Module-to-store linear memory address mapping, if any.
      getter memory_addrs : Array(UInt32)?

      # Module-to-store table address mapping, if any.
      getter table_addrs : Array(UInt32)?

      # Module-to-store function address mapping, if any.
      getter function_addrs : Array(UInt32)?

      # Instance whose code is running, if known.
      getter instance : ModuleInstance?

      # Module-to-store global address mapping, if any.
      getter global_addrs : Array(UInt32)?

      # Module-to-store exception tag address mapping, if any.
      getter tag_addrs : Array(UInt32)?

      # Execution limits enforced during helper calls (gas, call depth, memory growth).
      getter limits : ExecutionLimits

      # Side-table of AST instructions invoked via `FlatOpKind::RuntimeHelper`.
      getter helper_ops : Array(AST::Instruction)

      # Compiled `try_table` catch tables indexed by `TryPush` table ID.
      getter try_tables : Array(Array(TryCatchEntry))

      # Active `AST::Module` used for type and subtype resolution.
      getter current_module : AST::Module?

      # Arena holding boxed non-scalar `Value`s (`v128`, references, GC structs/arrays).
      getter value_arena : Array(Value)

      # Stack of active `try_table` handler indices for exception unwinding.
      getter try_stack : Array(Int32)

      # Pending Crystal exception captured across the C-ABI trampoline boundary.
      property pending_error : Exception? = nil

      # Creates a new `RuntimeHelperState` for a single JIT invocation.
      #
      # Parameters:
      # - `store`: Runtime `Store`
      # - `memory_addrs`: Module memory address table (or `nil`)
      # - `table_addrs`: Module table address table (or `nil`)
      # - `function_addrs`: Module function address table (or `nil`)
      # - `tag_addrs`: Module exception tag address table (or `nil`)
      # - `limits`: Active `ExecutionLimits`
      # - `helper_ops`: AST instructions referenced by JIT helper call sites
      # - `try_tables`: Compiled exception catch tables for `try_table` blocks
      # - `current_module`: Active `AST::Module` for type lookups (optional)
      def initialize(
        @store : Store,
        @memory_addrs : Array(UInt32)?,
        @table_addrs : Array(UInt32)?,
        @function_addrs : Array(UInt32)?,
        @tag_addrs : Array(UInt32)?,
        @limits : ExecutionLimits,
        @helper_ops : Array(AST::Instruction),
        @try_tables : Array(Array(TryCatchEntry)) = [] of Array(TryCatchEntry),
        @current_module : AST::Module? = nil,
        @global_addrs : Array(UInt32)? = nil,
        @instance : ModuleInstance? = nil,
      )
        @value_arena = [] of Value
        @try_stack = [] of Int32
      end

      # Encodes a `Value` into a 64-bit JIT stack slot.
      #
      # Scalar numeric values (`i32`, `i64`, `f32`, `f64`) are stored directly as raw
      # bits; all other values (`v128`, references, GC objects) are appended to
      # `value_arena` and represented by their arena index.
      #
      # Parameters:
      # - `v`: Runtime `Value` to encode
      #
      # Returns the encoded `UInt64` stack slot representation.
      def box_value(v : Value) : UInt64
        case v.kind
        when .i32? then v.as_i32.unsafe_as(UInt32).to_u64
        when .i64? then v.as_i64.unsafe_as(UInt64)
        when .f32? then v.as_f32.unsafe_as(UInt32).to_u64
        when .f64? then v.as_f64.unsafe_as(UInt64)
        else
          idx = @value_arena.size
          @value_arena << v
          idx.to_u64
        end
      end

      # Decodes a 64-bit JIT stack slot back into a typed `Value`.
      #
      # Parameters:
      # - `raw`: Raw `UInt64` value popped from the JIT operand stack
      # - `type`: Expected `Types::ValueType`
      #
      # Returns the reconstructed `Value` (reading from `value_arena` for non-scalar types).
      def unbox_value(raw : UInt64, type : Types::ValueType) : Value
        case type
        when .i32? then Value.i32((raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Int32))
        when .i64? then Value.i64(raw.unsafe_as(Int64))
        when .f32? then Value.f32((raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Float32))
        when .f64? then Value.f64(raw.unsafe_as(Float64))
        else
          @value_arena[raw.to_i32]
        end
      end
    end

    # C-ABI trampoline called directly from AArch64/x86_64 JIT machine code.
    # :nodoc:
    JIT_HELPER_TRAMPOLINE = ->(ctx : Pointer(JitContext), op_idx : UInt32) : Nil {
      state_ptr = ctx.value.helper_data
      if state_ptr.null?
        ctx.value.trap_code = TrapCode::RuntimeHelperTrap.value
        return
      end
      state = Box(RuntimeHelperState).unbox(state_ptr)
      begin
        if (op_idx & HELPER_TAG_HOST_CALL) != 0
          fidx = op_idx & 0x7FFF_FFFF_u32
          execute_host_or_external_call(ctx, state, fidx)
        elsif op_idx == HELPER_TAG_TRY_POP
          state.try_stack.pop?
        elsif (op_idx & HELPER_TAG_TRY_PUSH) != 0
          state.try_stack << (op_idx & 0x3FFF_FFFF_u32).to_i32
        else
          instr = state.helper_ops[op_idx]
          execute_runtime_helper(ctx, state, instr)
        end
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

    private def self.invoke_function_from_jit(ctx : Pointer(JitContext), state : RuntimeHelperState, callee : Store::FunctionInstance) : Nil
      ptypes = callee.type.params.types
      args = Array(Value).new(ptypes.size)
      (ptypes.size - 1).downto(0) do |i|
        args << state.unbox_value(pop_u64(ctx), ptypes[i])
      end
      args.reverse!

      # The callee may read or write our globals (directly or by re-entering this
      # instance), so publish them first and re-read them afterwards.
      globals = state.global_addrs
      globals = nil if ctx.value.globals_ptr.null?
      sync_globals_out(state.store, globals, ctx.value.globals_ptr, globals.size) if globals
      results = begin
        case callee
        when Store::HostFunction
          callee.invoke(args, Caller.new(state.instance))
        when Store::WasmFunction
          if ctx.value.call_depth >= ctx.value.max_call_depth
            raise Error::CallStackLimitExceeded.new(ctx.value.max_call_depth.to_u32)
          end
          owner = callee.owner
          memory_addrs = owner ? owner.memory_addrs : state.memory_addrs
          mem64 = memory_addrs && !memory_addrs.empty? ? state.store.memory(memory_addrs[0]).memory64? : false
          jf = callee.jit_function(JitConfig.default, !state.limits.max_instructions.nil?, mem64)
          raise Error::RuntimeError.new("JIT compilation failed for callee") unless jf
          callee.jit_call_count &+= 1_u32
          bc = callee.compiled_bytecode
          gas_used = ctx.value.gas_used
          begin
            run(
              jf, args, state.store, memory_addrs, state.limits, JitConfig.default,
              callee.jit_func_table, callee.jit_func_table_size,
              owner ? owner.global_addrs : state.global_addrs,
              pointerof(gas_used), bc.try(&.helper_ops),
              owner ? owner.table_addrs : state.table_addrs,
              owner ? owner.function_addrs : state.function_addrs,
              owner ? owner.module : state.current_module,
              owner ? owner.tag_addrs : state.tag_addrs,
              bc.try(&.try_tables), ctx.value.call_depth + 1, owner
            ).not_nil!
          ensure
            ctx.value.gas_used = gas_used
          end
        else
          raise Error::RuntimeError.new("Unknown function type: #{callee.class}")
        end
      ensure
        sync_globals_in(state.store, globals, ctx.value.globals_ptr, globals.size) if globals
      end

      results.each do |res|
        push_u64(ctx, state.box_value(res))
      end
      # Refresh mem0 pointer/size in case callee grew memory
      if (addrs = state.memory_addrs) && !addrs.empty?
        m0 = state.store.memory(addrs[0])
        ctx.value.mem_base = m0.unsafe_data_ptr
        ctx.value.mem_size = m0.byte_size
      end
    end

    private def self.execute_host_or_external_call(ctx : Pointer(JitContext), state : RuntimeHelperState, fidx : UInt32) : Nil
      faddr = state.function_addrs ? state.function_addrs.not_nil![fidx] : fidx
      callee = state.store.function(faddr)
      invoke_function_from_jit(ctx, state, callee)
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
      when AST::MemoryInstruction
        # Non-zero memory index (multi-memory)
        addrs = state.memory_addrs
        mem = state.store.memory(addrs ? addrs[instr.memarg.mem_idx] : instr.memarg.mem_idx)
        off = instr.memarg.offset
        case instr.opcode
        when .i32_load?
          base = mem.memory64? ? pop_u64(ctx) : pop_u64(ctx).to_u32!.to_u64
          push_u64(ctx, mem.read_i32((base + off).to_u32).unsafe_as(UInt32).to_u64)
        when .i32_store?
          val = pop_u64(ctx).to_u32!.unsafe_as(Int32)
          base = mem.memory64? ? pop_u64(ctx) : pop_u64(ctx).to_u32!.to_u64
          mem.write_i32((base + off).to_u32, val)
        when .i64_load?
          base = mem.memory64? ? pop_u64(ctx) : pop_u64(ctx).to_u32!.to_u64
          push_u64(ctx, mem.read_i64((base + off).to_u32).unsafe_as(UInt64))
        when .i64_store?
          val = pop_u64(ctx).unsafe_as(Int64)
          base = mem.memory64? ? pop_u64(ctx) : pop_u64(ctx).to_u32!.to_u64
          mem.write_i64((base + off).to_u32, val)
        else
          raise Error::RuntimeError.new("Unsupported multi-memory opcode: #{instr.opcode}")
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
      when AST::RefFuncInstruction
        push_u64(ctx, state.box_value(Value.func_ref(instr.func_idx)))
      when AST::RefNullInstruction
        val = case instr.ref_type
              when .func_ref?   then Value.func_ref(nil)
              when .extern_ref? then Value.extern_ref(nil)
              else                   Value.func_ref(nil)
              end
        push_u64(ctx, state.box_value(val))
      when AST::CallRefInstruction
        ref_val = state.value_arena[pop_u64(ctx).to_i32]
        fidx = ref_val.as_func_ref
        raise Error::Trap.new("null function reference") unless fidx
        faddr = state.function_addrs ? state.function_addrs.not_nil![fidx] : fidx
        invoke_function_from_jit(ctx, state, state.store.function(faddr))
      when AST::CallIndirectInstruction
        elem_idx = pop_u64(ctx).to_u32!
        taddrs = state.table_addrs
        table = state.store.table(taddrs ? taddrs[instr.table_idx] : instr.table_idx)
        raise Error::UndefinedElement.new(elem_idx) if elem_idx >= table.size
        fidx = table.get(elem_idx)
        raise Error::UninitializedElement.new(elem_idx) unless fidx
        faddr = state.function_addrs ? state.function_addrs.not_nil![fidx] : fidx
        callee = state.store.function(faddr)
        if mod = state.current_module
          expected_type = mod.types[instr.type_idx]
          unless callee.type == expected_type
            raise Error::IndirectCallTypeMismatch.new
          end
        end
        invoke_function_from_jit(ctx, state, callee)
      when AST::ThrowInstruction
        tag_addr = state.tag_addrs ? state.tag_addrs.not_nil![instr.tag_idx] : instr.tag_idx
        tag = state.store.tag(tag_addr)
        ptypes = tag.type.params.types
        payload = Array(Value).new(ptypes.size)
        (ptypes.size - 1).downto(0) { |i| payload << state.unbox_value(pop_u64(ctx), ptypes[i]) }
        payload.reverse!

        # Search active try_table catch handlers from innermost to outermost
        matched_target : Int32? = nil
        matched_kind : UInt8 = 0_u8
        while !state.try_stack.empty?
          tidx = state.try_stack.pop
          state.try_tables[tidx].each do |clause|
            if clause.kind == 2_u8 || clause.kind == 3_u8 || clause.tag_idx == instr.tag_idx
              matched_target = clause.target_pc
              matched_kind = clause.kind
              break
            end
          end
          break if matched_target
        end

        if target_pc = matched_target
          if matched_kind == 0_u8 || matched_kind == 1_u8
            payload.each { |v| push_u64(ctx, state.box_value(v)) }
          end
          if matched_kind == 1_u8 || matched_kind == 3_u8
            exn_addr = state.store.add_exn(ExnInstance.new(tag_addr, payload))
            push_u64(ctx, state.box_value(Value.exn_ref(exn_addr)))
          end
          ctx.value.catch_target_pc = target_pc
        else
          exn_addr = state.store.add_exn(ExnInstance.new(tag_addr, payload))
          raise WasmThrownException.new(exn_addr)
        end
      when AST::GcTypeInstruction
        mod = state.current_module.not_nil!
        sub_type = mod.sub_types[instr.type_idx]
        case instr.gc_opcode
        when .struct_new?
          st = sub_type.composite.as(Types::StructType)
          fields = Array(Value).new(st.fields.size)
          (st.fields.size - 1).downto(0) { |i| fields << state.unbox_value(pop_u64(ctx), storage_to_value_type(st.fields[i].storage_type)) }
          fields.reverse!
          addr = state.store.add_struct(GcStructInstance.new(instr.type_idx, fields))
          push_u64(ctx, state.box_value(Value.struct_ref(addr)))
        when .array_get?
          idx = pop_u64(ctx).to_u32!
          arr_ref = state.value_arena[pop_u64(ctx).to_i32]
          addr = arr_ref.as_array_ref || raise Error::Trap.new("null array reference")
          val = state.store.gc_array(addr).elements[idx]
          push_u64(ctx, state.box_value(val))
        else
          raise Error::RuntimeError.new("Unsupported GC type opcode: #{instr.gc_opcode}")
        end
      when AST::GcStructFieldInstruction
        ref_val = state.value_arena[pop_u64(ctx).to_i32]
        addr = ref_val.as_struct_ref || raise Error::Trap.new("null struct reference")
        val = state.store.gc_struct(addr).fields[instr.field_idx]
        push_u64(ctx, state.box_value(val))
      when AST::GcArrayNewFixedInstruction
        mod = state.current_module.not_nil!
        arr_t = mod.sub_types[instr.type_idx].composite.as(Types::ArrayType)
        elem_vt = storage_to_value_type(arr_t.element.storage_type)
        elems = Array(Value).new(instr.count.to_i32)
        instr.count.times { elems << state.unbox_value(pop_u64(ctx), elem_vt) }
        elems.reverse!
        addr = state.store.add_array(GcArrayInstance.new(instr.type_idx, elems))
        push_u64(ctx, state.box_value(Value.array_ref(addr)))
      when AST::GcRefCastInstruction
        ref_val = state.value_arena[pop_u64(ctx).to_i32]
        mod = state.current_module.not_nil!
        actual_idx : UInt32? = case ref_val.kind
        when .struct_ref? then ref_val.as_struct_ref.try { |a| state.store.gc_struct(a).type_idx }
        when .array_ref?  then ref_val.as_array_ref.try { |a| state.store.gc_array(a).type_idx }
        else                   nil
        end
        matched = if aidx = actual_idx
                    if instr.heap_type.concrete?
                      target_idx = instr.heap_type.type_index.not_nil!
                      is_subtype?(mod, aidx, target_idx)
                    else
                      true
                    end
                  else
                    instr.nullable?
                  end
        case instr.gc_opcode
        when .ref_test?
          push_u64(ctx, matched ? 1_u64 : 0_u64)
        when .ref_cast?
          raise Error::Trap.new("cast failure") unless matched
          push_u64(ctx, state.box_value(ref_val))
        end
      when AST::GcSimpleInstruction
        case instr.gc_opcode
        when .array_len?
          ref_val = state.value_arena[pop_u64(ctx).to_i32]
          addr = ref_val.as_array_ref || raise Error::Trap.new("null array reference")
          push_u64(ctx, state.store.gc_array(addr).elements.size.to_u64)
        when .ref_i31?
          v = pop_u64(ctx).to_u32!.unsafe_as(Int32)
          push_u64(ctx, state.box_value(Value.i31_ref(v)))
        when .i31_get_s?
          ref_val = state.value_arena[pop_u64(ctx).to_i32]
          signed = ref_val.as_i31_s || raise Error::Trap.new("null i31 reference")
          push_u64(ctx, signed.unsafe_as(UInt32).to_u64)
        when .i31_get_u?
          ref_val = state.value_arena[pop_u64(ctx).to_i32]
          unsigned = ref_val.as_i31_u || raise Error::Trap.new("null i31 reference")
          push_u64(ctx, unsigned.to_u64)
        else
          raise Error::RuntimeError.new("Unsupported GC simple opcode: #{instr.gc_opcode}")
        end
      when AST::SimdInstruction
        case instr.simd_opcode
        when .i32x4_splat?
          v = pop_u64(ctx).to_u32!.to_u64
          pair = v | (v << 32)
          push_u64(ctx, state.box_value(Value.v128(V128.new(pair, pair))))
        when .i32x4_add?
          b = state.value_arena[pop_u64(ctx).to_i32].as_v128
          a = state.value_arena[pop_u64(ctx).to_i32].as_v128
          l0 = ((a.lo & 0xFFFF_FFFF_u64) &+ (b.lo & 0xFFFF_FFFF_u64)) & 0xFFFF_FFFF_u64
          l1 = (((a.lo >> 32) &+ (b.lo >> 32)) & 0xFFFF_FFFF_u64) << 32
          h0 = ((a.hi & 0xFFFF_FFFF_u64) &+ (b.hi & 0xFFFF_FFFF_u64)) & 0xFFFF_FFFF_u64
          h1 = (((a.hi >> 32) &+ (b.hi >> 32)) & 0xFFFF_FFFF_u64) << 32
          push_u64(ctx, state.box_value(Value.v128(V128.new(l0 | l1, h0 | h1))))
        else
          raise Error::RuntimeError.new("Unsupported SIMD opcode: #{instr.simd_opcode}")
        end
      when AST::SimdLaneInstruction
        case instr.simd_opcode
        when .i32x4_extract_lane?
          v = state.value_arena[pop_u64(ctx).to_i32].as_v128
          lane = instr.lane
          raw = case lane
                when 0 then (v.lo & 0xFFFF_FFFF_u64)
                when 1 then (v.lo >> 32) & 0xFFFF_FFFF_u64
                when 2 then (v.hi & 0xFFFF_FFFF_u64)
                else        (v.hi >> 32) & 0xFFFF_FFFF_u64
                end
          push_u64(ctx, raw)
        else
          raise Error::RuntimeError.new("Unsupported SIMD lane opcode: #{instr.simd_opcode}")
        end
      when AST::SimpleInstruction
        case instr.opcode
        when .ref_as_non_null?
          raw = pop_u64(ctx)
          ref_val = state.value_arena[raw.to_i32]
          raise Error::Trap.new("null reference") if ref_val.is_null_ref?
          push_u64(ctx, raw)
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

    private def self.storage_to_value_type(st : Types::StorageType) : Types::ValueType
      case st
      when Types::ValueType  then st
      when Types::PackedType then Types::ValueType::I32
      else                        Types::ValueType::AnyRef
      end
    end

    private def self.is_subtype?(mod : AST::Module, actual : UInt32, target : UInt32) : Bool
      return true if actual == target
      sub = mod.sub_types[actual]?
      return false unless sub
      sub.super_types.any? { |sup| is_subtype?(mod, sup, target) }
    end

    # Executes a JIT-compiled WebAssembly function with full `Store` integration.
    #
    # Automatically binds linear memory 0, synchronizes module globals in and out,
    # attaches the C-ABI `JIT_HELPER_TRAMPOLINE` for runtime helper / host calls /
    # WasmGC / SIMD / exception handling, and re-raises any trapped or thrown
    # `Awsm::Error` captured inside the trampoline.
    #
    # Parameters:
    # - `jit_fn`: Compiled native function to execute
    # - `args`: Input argument values matching the function's parameter types
    # - `store`: Runtime `Store`
    # - `memory_addrs`: Module memory address table (or `nil`)
    # - `limits`: Active `ExecutionLimits`
    # - `config`: JIT execution configuration (defaults to `JitConfig.default`)
    # - `func_table`: Pointer to the module-wide direct-call JIT function table
    # - `func_table_size`: Number of entries in `func_table`
    # - `global_addrs`: Module global address table to synchronize (optional)
    # - `gas_used_out`: Optional output pointer receiving the updated instruction count
    # - `helper_ops`: Side-table AST instructions for `RuntimeHelper` ops
    # - `table_addrs`: Module table address table (optional)
    # - `function_addrs`: Module function address table (optional)
    # - `current_module`: Active `AST::Module` for type lookups (optional)
    # - `tag_addrs`: Module exception tag address table (optional)
    # - `try_tables`: Compiled `try_table` catch tables (optional)
    # - `initial_call_depth`: Current nested call depth (defaults to `0`)
    #
    # Returns the function's result `Array(Value)`, or `nil` if the underlying JIT
    # engine declines execution.
    # Raises `Error::Trap`, `Error::GasExhausted`, `Error::CallStackLimitExceeded`,
    # `WasmThrownException`, or other `Error::Base` subclasses on runtime traps.
    #
    # ```
    # results = Awsm::Runtime::JIT::Engine.run(
    #   jit_fn, [Awsm::Value.i32(2), Awsm::Value.i32(3)],
    #   store, memory_addrs, Awsm::Runtime::ExecutionLimits.default
    # )
    # ```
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
      tag_addrs : Array(UInt32)? = nil,
      try_tables : Array(Array(TryCatchEntry))? = nil,
      initial_call_depth : Int32 = 0,
      instance : ModuleInstance? = nil,
    ) : Array(Value)?
      mem0 : Memory? = if addrs = memory_addrs
        addrs.empty? ? nil : store.memory(addrs[0])
      else
        nil
      end

      mem_base = mem0 ? mem0.unsafe_data_ptr : Pointer(UInt8).null
      mem_size = mem0 ? mem0.byte_size : 0_u64
      max_depth = limits.max_call_depth.try(&.to_i32) || 1024
      gas_limit = limits.max_instructions || UInt64::MAX

      hs = RuntimeHelperState.new(
        store, memory_addrs, table_addrs, function_addrs, tag_addrs, limits,
        helper_ops || [] of AST::Instruction,
        try_tables || [] of Array(TryCatchEntry),
        current_module, global_addrs, instance
      )
      helper_fn = JIT_HELPER_TRAMPOLINE.pointer
      helper_data = Box.box(hs)

      g_addrs = global_addrs
      begin
        if g_addrs && !g_addrs.empty?
          gcount = g_addrs.size
          if gcount <= 32
            gbuf = uninitialized StaticArray(UInt64, 32)
            sync_globals_in(store, g_addrs, gbuf.to_unsafe, gcount)
            begin
              return run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, gbuf.to_unsafe, gcount.to_u32, gas_limit, gas_used_out, helper_fn, helper_data, initial_call_depth)
            ensure
              sync_globals_out(store, g_addrs, gbuf.to_unsafe, gcount)
            end
          else
            gbuf_slice = Slice(UInt64).new(gcount, 0_u64)
            sync_globals_in(store, g_addrs, gbuf_slice.to_unsafe, gcount)
            begin
              return run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, gbuf_slice.to_unsafe, gcount.to_u32, gas_limit, gas_used_out, helper_fn, helper_data, initial_call_depth)
            ensure
              sync_globals_out(store, g_addrs, gbuf_slice.to_unsafe, gcount)
            end
          end
        end

        run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size, Pointer(UInt64).null, 0_u32, gas_limit, gas_used_out, helper_fn, helper_data, initial_call_depth)
      rescue ex : Error::RuntimeError
        if err = hs.pending_error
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
