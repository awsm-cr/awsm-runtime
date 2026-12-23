require "awsm-jit"

module Awsm::Runtime
  module BytecodeCompiler
    def self.compile(func : Store::WasmFunction) : CompiledFunction?
      compile(func.type, func.code, func.locals)
    end
  end

  module JIT::Engine
    # Store-aware convenience overload used by `awsm-runtime`.
    def self.run(
      jit_fn : CompiledJitFunction,
      args : Array(Value),
      store : Store,
      memory_addrs : Array(UInt32)?,
      limits : ExecutionLimits,
      config : JitConfig = JitConfig.default,
      func_table : Pointer(Pointer(Void)) = Pointer(Pointer(Void)).null,
      func_table_size : UInt32 = 0_u32,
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

      run(jit_fn, args, mem_base, mem_size, max_depth, config, func_table, func_table_size)
    end
  end

  # call frames (zero heap allocations per call or loop iteration).
  module FlatVM
    private struct CallFrame
      property ops : Pointer(FlatOp)
      property pc : Int32
      property local_base : Int32
      property result_count : Int32

      def initialize(@ops : Pointer(FlatOp), @pc : Int32, @local_base : Int32, @result_count : Int32)
      end
    end

    @[AlwaysInline]
    private def self.box(raw : UInt64, type : Types::ValueType) : Value
      case type
      when .i32? then Value.i32((raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Int32))
      when .i64? then Value.i64(raw.unsafe_as(Int64))
      when .f32? then Value.f32((raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Float32))
      when .f64? then Value.f64(raw.unsafe_as(Float64))
      else            Value.i32(0)
      end
    end

    @[AlwaysInline]
    private def self.unbox(v : Value) : UInt64
      case v.kind
      when .i32? then v.as_i32.unsafe_as(UInt32).to_u64
      when .i64? then v.as_i64.unsafe_as(UInt64)
      when .f32? then v.as_f32.unsafe_as(UInt32).to_u64
      when .f64? then v.as_f64.unsafe_as(UInt64)
      else            0_u64
      end
    end

    def self.run(
      entry : CompiledFunction,
      args : Array(Value),
      store : Store,
      memory_addrs : Array(UInt32)?,
      function_addrs : Array(UInt32)?,
      limits : ExecutionLimits,
    ) : {Array(Value), UInt64}?
      # Pre-allocate unboxed operand stack, locals stack, and call frames
      stack = Pointer(UInt64).malloc(16384)
      locals = Pointer(UInt64).malloc(16384)
      frames = Pointer(CallFrame).malloc(2048)

      sp = 0
      fp = 0
      local_base = 0
      local_top = entry.local_count
      max_depth = limits.max_call_depth.try(&.to_i32) || 2048

      # Populate entry args and zero-initialize extra locals
      args.each_with_index { |v, i| locals[i] = unbox(v) }
      (entry.param_count...entry.local_count).each { |i| locals[i] = 0_u64 }

      # Cache memory 0 pointer if present (for 32-bit memory fast path)
      mem0 : Memory? = if addrs = memory_addrs
        addrs.empty? ? nil : store.memory(addrs[0])
      else
        nil
      end
      # Don't use flat VM for memory64 yet (AST executor handles memory64)
      return nil if mem0 && mem0.memory64?

      ops = entry.ops.to_unsafe
      pc = 0
      executed = 0_u64

      loop do
        instr = ops[pc]
        pc &+= 1
        executed &+= 1

        case instr.op
        when .const64?
          stack[sp] = instr.b.unsafe_as(UInt64)
          sp &+= 1
        when .local_get?
          stack[sp] = locals[local_base &+ instr.a.to_i32]
          sp &+= 1
        when .local_set?
          sp &-= 1
          locals[local_base &+ instr.a.to_i32] = stack[sp]
        when .local_tee?
          locals[local_base &+ instr.a.to_i32] = stack[sp &- 1]
        when .drop?
          sp &-= 1
        when .select?
          sp &-= 3
          c = (stack[sp &+ 2] & 0xFFFF_FFFF_u64).to_u32
          stack[sp] = c != 0 ? stack[sp] : stack[sp &+ 1]
          sp &+= 1
        when .nop?
          # no-op
        when .unreachable?
          raise Error::Unreachable.new
        when .jump?
          pc = instr.a.to_i32
        when .jump_if?
          sp &-= 1
          if (stack[sp] & 0xFFFF_FFFF_u64) != 0_u64
            pc = instr.a.to_i32
          end
        when .jump_if_zero?
          sp &-= 1
          if (stack[sp] & 0xFFFF_FFFF_u64) == 0_u64
            pc = instr.a.to_i32
          end
        when .i32_add?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32!
          stack[sp &- 1] = (a &+ b).to_u64
        when .i32_sub?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32!
          stack[sp &- 1] = (a &- b).to_u64
        when .i32_mul?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32!
          stack[sp &- 1] = (a &* b).to_u64
        when .i32_div_s?
          sp &-= 1
          a = stack[sp &- 1].to_u32!.unsafe_as(Int32)
          b = stack[sp].to_u32!.unsafe_as(Int32)
          raise Error::DivisionByZero.new if b == 0
          raise Error::IntegerOverflow.new("i32.div_s") if a == Int32::MIN && b == -1
          stack[sp &- 1] = a.tdiv(b).unsafe_as(UInt32).to_u64
        when .i32_div_u?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32!
          raise Error::DivisionByZero.new if b == 0
          stack[sp &- 1] = (a // b).to_u64
        when .i32_rem_s?
          sp &-= 1
          a = stack[sp &- 1].to_u32!.unsafe_as(Int32)
          b = stack[sp].to_u32!.unsafe_as(Int32)
          raise Error::DivisionByZero.new if b == 0
          stack[sp &- 1] = (a == Int32::MIN && b == -1 ? 0_i32 : a.remainder(b)).unsafe_as(UInt32).to_u64
        when .i32_rem_u?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32!
          raise Error::DivisionByZero.new if b == 0
          stack[sp &- 1] = (a % b).to_u64
        when .i32_and?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! & stack[sp].to_u32!).to_u64
        when .i32_or?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! | stack[sp].to_u32!).to_u64
        when .i32_xor?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! ^ stack[sp].to_u32!).to_u64
        when .i32_shl?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! << (stack[sp].to_u32! & 31_u32)).to_u64
        when .i32_shr_s?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32!.unsafe_as(Int32) >> (stack[sp].to_u32! & 31_u32)).unsafe_as(UInt32).to_u64
        when .i32_shr_u?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! >> (stack[sp].to_u32! & 31_u32)).to_u64
        when .i32_rotl?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32! & 31_u32
          stack[sp &- 1] = (b == 0 ? a : ((a << b) | (a >> (32_u32 - b)))).to_u64
        when .i32_rotr?
          sp &-= 1
          a = stack[sp &- 1].to_u32!
          b = stack[sp].to_u32! & 31_u32
          stack[sp &- 1] = (b == 0 ? a : ((a >> b) | (a << (32_u32 - b)))).to_u64
        when .i32_clz?
          stack[sp &- 1] = stack[sp &- 1].to_u32!.leading_zeros_count.to_u64
        when .i32_ctz?
          stack[sp &- 1] = stack[sp &- 1].to_u32!.trailing_zeros_count.to_u64
        when .i32_popcnt?
          stack[sp &- 1] = stack[sp &- 1].to_u32!.popcount.to_u64
        when .i32_eqz?
          stack[sp &- 1] = (stack[sp &- 1].to_u32! == 0_u32) ? 1_u64 : 0_u64
        when .i32_eq?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! == stack[sp].to_u32!) ? 1_u64 : 0_u64
        when .i32_ne?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! != stack[sp].to_u32!) ? 1_u64 : 0_u64
        when .i32_lt_s?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32!.unsafe_as(Int32) < stack[sp].to_u32!.unsafe_as(Int32)) ? 1_u64 : 0_u64
        when .i32_lt_u?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! < stack[sp].to_u32!) ? 1_u64 : 0_u64
        when .i32_gt_s?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32!.unsafe_as(Int32) > stack[sp].to_u32!.unsafe_as(Int32)) ? 1_u64 : 0_u64
        when .i32_gt_u?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! > stack[sp].to_u32!) ? 1_u64 : 0_u64
        when .i32_le_s?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32!.unsafe_as(Int32) <= stack[sp].to_u32!.unsafe_as(Int32)) ? 1_u64 : 0_u64
        when .i32_le_u?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! <= stack[sp].to_u32!) ? 1_u64 : 0_u64
        when .i32_ge_s?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32!.unsafe_as(Int32) >= stack[sp].to_u32!.unsafe_as(Int32)) ? 1_u64 : 0_u64
        when .i32_ge_u?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].to_u32! >= stack[sp].to_u32!) ? 1_u64 : 0_u64

          # i64 ops
        when .i64_add?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] &+ stack[sp]
        when .i64_sub?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] &- stack[sp]
        when .i64_mul?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] &* stack[sp]
        when .i64_eqz?
          stack[sp &- 1] = stack[sp &- 1] == 0_u64 ? 1_u64 : 0_u64
        when .i64_eq?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] == stack[sp] ? 1_u64 : 0_u64
        when .i64_ne?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] != stack[sp] ? 1_u64 : 0_u64
        when .i64_lt_s?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1].unsafe_as(Int64) < stack[sp].unsafe_as(Int64) ? 1_u64 : 0_u64
        when .i64_lt_u?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] < stack[sp] ? 1_u64 : 0_u64
        when .i64_gt_s?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1].unsafe_as(Int64) > stack[sp].unsafe_as(Int64) ? 1_u64 : 0_u64
        when .i64_gt_u?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] > stack[sp] ? 1_u64 : 0_u64
        when .i64_le_s?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1].unsafe_as(Int64) <= stack[sp].unsafe_as(Int64) ? 1_u64 : 0_u64
        when .i64_le_u?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] <= stack[sp] ? 1_u64 : 0_u64
        when .i64_ge_s?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1].unsafe_as(Int64) >= stack[sp].unsafe_as(Int64) ? 1_u64 : 0_u64
        when .i64_ge_u?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] >= stack[sp] ? 1_u64 : 0_u64
        when .i64_and?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] & stack[sp]
        when .i64_or?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] | stack[sp]
        when .i64_xor?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] ^ stack[sp]
        when .i64_shl?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] << (stack[sp] & 63_u64)
        when .i64_shr_s?
          sp &-= 1; stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Int64) >> (stack[sp] & 63_u64)).unsafe_as(UInt64)
        when .i64_shr_u?
          sp &-= 1; stack[sp &- 1] = stack[sp &- 1] >> (stack[sp] & 63_u64)

          # Memory fast path (mem0)
        when .i32_load?
          m = mem0.not_nil!
          base = stack[sp &- 1].to_u32!
          addr64 = base.to_u64 + instr.b.unsafe_as(UInt64)
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, 4_u32, m.byte_size.to_u32) if addr64 > UInt32::MAX.to_u64
          stack[sp &- 1] = m.read_i32(addr64.to_u32).unsafe_as(UInt32).to_u64
        when .i32_store?
          m = mem0.not_nil!
          sp &-= 2
          base = stack[sp].to_u32!
          val = stack[sp &+ 1].to_u32!.unsafe_as(Int32)
          addr64 = base.to_u64 + instr.b.unsafe_as(UInt64)
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, 4_u32, m.byte_size.to_u32) if addr64 > UInt32::MAX.to_u64
          m.write_i32(addr64.to_u32, val)
        when .i64_load?
          m = mem0.not_nil!
          base = stack[sp &- 1].to_u32!
          addr64 = base.to_u64 + instr.b.unsafe_as(UInt64)
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, 8_u32, m.byte_size.to_u32) if addr64 > UInt32::MAX.to_u64
          stack[sp &- 1] = m.read_i64(addr64.to_u32).unsafe_as(UInt64)
        when .i64_store?
          m = mem0.not_nil!
          sp &-= 2
          base = stack[sp].to_u32!
          val = stack[sp &+ 1].unsafe_as(Int64)
          addr64 = base.to_u64 + instr.b.unsafe_as(UInt64)
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, 8_u32, m.byte_size.to_u32) if addr64 > UInt32::MAX.to_u64
          m.write_i64(addr64.to_u32, val)
        when .i32_load8_u?
          m = mem0.not_nil!
          base = stack[sp &- 1].to_u32!
          addr64 = base.to_u64 + instr.b.unsafe_as(UInt64)
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, 1_u32, m.byte_size.to_u32) if addr64 > UInt32::MAX.to_u64
          stack[sp &- 1] = m.read_byte(addr64.to_u32).to_u64
        when .i32_store8?
          m = mem0.not_nil!
          sp &-= 2
          base = stack[sp].to_u32!
          val = (stack[sp &+ 1].to_u32! & 0xFF_u32).to_u8
          addr64 = base.to_u64 + instr.b.unsafe_as(UInt64)
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, 1_u32, m.byte_size.to_u32) if addr64 > UInt32::MAX.to_u64
          m.write_byte(addr64.to_u32, val)

          # f64 ops
        when .f64_add?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) + stack[sp].unsafe_as(Float64)).unsafe_as(UInt64)
        when .f64_sub?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) - stack[sp].unsafe_as(Float64)).unsafe_as(UInt64)
        when .f64_mul?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) * stack[sp].unsafe_as(Float64)).unsafe_as(UInt64)
        when .f64_div?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) / stack[sp].unsafe_as(Float64)).unsafe_as(UInt64)
        when .f64_eq?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) == stack[sp].unsafe_as(Float64)) ? 1_u64 : 0_u64
        when .f64_ne?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) != stack[sp].unsafe_as(Float64)) ? 1_u64 : 0_u64
        when .f64_lt?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) < stack[sp].unsafe_as(Float64)) ? 1_u64 : 0_u64
        when .f64_gt?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) > stack[sp].unsafe_as(Float64)) ? 1_u64 : 0_u64
        when .f64_le?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) <= stack[sp].unsafe_as(Float64)) ? 1_u64 : 0_u64
        when .f64_ge?
          sp &-= 1
          stack[sp &- 1] = (stack[sp &- 1].unsafe_as(Float64) >= stack[sp].unsafe_as(Float64)) ? 1_u64 : 0_u64
        when .f64_convert_i32_s?
          stack[sp &- 1] = stack[sp &- 1].to_u32!.unsafe_as(Int32).to_f64.unsafe_as(UInt64)
        when .f64_convert_i32_u?
          stack[sp &- 1] = stack[sp &- 1].to_u32!.to_f64.unsafe_as(UInt64)
          # Direct call (zero heap allocation!)
        when .call?
          fidx = instr.a
          faddr = function_addrs ? function_addrs[fidx] : fidx
          callee_inst = store.function(faddr)
          return nil unless callee_inst.is_a?(Store::WasmFunction)
          callee = callee_inst.compiled_bytecode
          return nil unless callee

          raise Error::CallStackLimitExceeded.new(max_depth.to_u32) if fp >= max_depth
          frames[fp] = CallFrame.new(ops, pc, local_base, callee.result_count)
          fp &+= 1

          new_base = local_top
          sp &-= callee.param_count
          callee.param_count.times { |i| locals[new_base &+ i] = stack[sp &+ i] }
          (callee.param_count...callee.local_count).each { |i| locals[new_base &+ i] = 0_u64 }

          local_base = new_base
          local_top = new_base &+ callee.local_count
          ops = callee.ops.to_unsafe
          pc = 0

          # Tail call (O(1) stack space, zero allocation!)
        when .return_call?
          fidx = instr.a
          faddr = function_addrs ? function_addrs[fidx] : fidx
          callee_inst = store.function(faddr)
          return nil unless callee_inst.is_a?(Store::WasmFunction)
          callee = callee_inst.compiled_bytecode
          return nil unless callee

          sp &-= callee.param_count
          callee.param_count.times { |i| locals[local_base &+ i] = stack[sp &+ i] }
          (callee.param_count...callee.local_count).each { |i| locals[local_base &+ i] = 0_u64 }
          local_top = local_base &+ callee.local_count
          ops = callee.ops.to_unsafe
          pc = 0

          # Return from frame
        when .return?
          if fp == 0
            results = Array(Value).new(entry.result_count)
            base_res = sp &- entry.result_count
            entry.result_count.times do |i|
              results << box(stack[base_res &+ i], entry.result_types[i])
            end
            # Subtract 1 for the synthetic trailing Return opcode
            return {results, executed > 0 ? executed - 1 : 0_u64}
          else
            fp &-= 1
            frame = frames[fp]
            local_top = local_base
            local_base = frame.local_base
            ops = frame.ops
            pc = frame.pc
          end
        else
          # Fallback to AST executor for any opcode not handled in the fast-path switch
          return nil
        end
      end
    end
  end
end
