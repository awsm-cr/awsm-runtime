# Core WebAssembly runtime namespace with 128-bit SIMD and Relaxed SIMD execution support.
#
# ```
# store = Awsm::Runtime::Store.new
# executor = Awsm::Runtime::Executor.new(store)
# ```
module Awsm::Runtime
  # Reopened `Executor` providing 128-bit WebAssembly SIMD and Relaxed SIMD
  # (`0xFD`-prefixed) instruction execution handlers.
  #
  # ```
  # store = Awsm::Runtime::Store.new
  # executor = Awsm::Runtime::Executor.new(store)
  # executor.execute_function_body(simd_instructions)
  # ```
  class Executor
    # Saturating helpers
    @[AlwaysInline]
    private def sat_i8(v : Int32) : Int8
      v < -128 ? -128_i8 : (v > 127 ? 127_i8 : v.to_i8)
    end

    @[AlwaysInline]
    private def sat_u8(v : Int32) : UInt8
      v < 0 ? 0_u8 : (v > 255 ? 255_u8 : v.to_u8)
    end

    @[AlwaysInline]
    private def sat_i16(v : Int32) : Int16
      v < -32768 ? -32768_i16 : (v > 32767 ? 32767_i16 : v.to_i16)
    end

    @[AlwaysInline]
    private def sat_u16(v : Int32) : UInt16
      v < 0 ? 0_u16 : (v > 65535 ? 65535_u16 : v.to_u16)
    end

    @[AlwaysInline]
    private def simd_f32_min(a : Float32, b : Float32) : Float32
      return Float32::NAN if a.nan? || b.nan?
      if a == 0.0_f32 && b == 0.0_f32
        return (a.unsafe_as(UInt32) | b.unsafe_as(UInt32)).unsafe_as(Float32)
      end
      a < b ? a : b
    end

    @[AlwaysInline]
    private def simd_f32_max(a : Float32, b : Float32) : Float32
      return Float32::NAN if a.nan? || b.nan?
      if a == 0.0_f32 && b == 0.0_f32
        return (a.unsafe_as(UInt32) & b.unsafe_as(UInt32)).unsafe_as(Float32)
      end
      a > b ? a : b
    end

    @[AlwaysInline]
    private def simd_f64_min(a : Float64, b : Float64) : Float64
      return Float64::NAN if a.nan? || b.nan?
      if a == 0.0_f64 && b == 0.0_f64
        return (a.unsafe_as(UInt64) | b.unsafe_as(UInt64)).unsafe_as(Float64)
      end
      a < b ? a : b
    end

    @[AlwaysInline]
    private def simd_f64_max(a : Float64, b : Float64) : Float64
      return Float64::NAN if a.nan? || b.nan?
      if a == 0.0_f64 && b == 0.0_f64
        return (a.unsafe_as(UInt64) & b.unsafe_as(UInt64)).unsafe_as(Float64)
      end
      a > b ? a : b
    end

    @[AlwaysInline]
    private def simd_f32_nearest(x : Float32) : Float32
      return Float32::NAN if x.nan?
      return x if x.infinite? || x == 0.0_f32
      x.round_even
    end

    @[AlwaysInline]
    private def simd_f64_nearest(x : Float64) : Float64
      return Float64::NAN if x.nan?
      return x if x.infinite? || x == 0.0_f64
      x.round_even
    end

    @[AlwaysInline]
    private def simd_trunc_sat_f32_s(x : Float32) : Int32
      return 0_i32 if x.nan?
      return Int32::MIN if x <= -2147483648.0_f32
      return Int32::MAX if x >= 2147483648.0_f32
      x.trunc.to_i32!
    end

    @[AlwaysInline]
    private def simd_trunc_sat_f32_u(x : Float32) : UInt32
      return 0_u32 if x.nan? || x < 1.0_f32
      return UInt32::MAX if x >= 4294967296.0_f32
      x.trunc.to_u32!
    end

    @[AlwaysInline]
    private def simd_trunc_sat_f64_s(x : Float64) : Int32
      return 0_i32 if x.nan?
      return Int32::MIN if x <= -2147483648.0_f64
      return Int32::MAX if x >= 2147483647.0_f64
      x.trunc.to_i32!
    end

    @[AlwaysInline]
    private def simd_trunc_sat_f64_u(x : Float64) : UInt32
      return 0_u32 if x.nan? || x < 1.0_f64
      return UInt32::MAX if x >= 4294967295.0_f64
      x.trunc.to_u32!
    end

    # Execute v128.const
    private def execute_simd_const(instr : AST::SimdConstInstruction) : Nil
      @operand_stack.push(Value.v128(V128.from_bytes(instr.bytes)))
    end

    # Execute i8x16.shuffle
    private def execute_simd_shuffle(instr : AST::SimdShuffleInstruction) : Nil
      b = @operand_stack.pop_v128
      a = @operand_stack.pop_v128
      lanes = instr.lanes
      res = V128.build_u8 do |i|
        idx = lanes[i]
        idx < 16 ? a.u8(idx) : b.u8(idx - 16)
      end
      @operand_stack.push(Value.v128(res))
    end

    # Execute SIMD extract_lane / replace_lane
    private def execute_simd_lane(instr : AST::SimdLaneInstruction) : Nil
      lane = instr.lane.to_i32
      case instr.simd_opcode
      when .i8x16_extract_lane_s?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.i32(v.i8(lane).to_i32))
      when .i8x16_extract_lane_u?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.i32(v.u8(lane).to_i32))
      when .i8x16_replace_lane?
        val = @operand_stack.pop_i32.to_u8!
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(v.with_u8(lane, val)))
      when .i16x8_extract_lane_s?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.i32(v.i16(lane).to_i32))
      when .i16x8_extract_lane_u?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.i32(v.u16(lane).to_i32))
      when .i16x8_replace_lane?
        val = @operand_stack.pop_i32.to_u16!
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(v.with_u16(lane, val)))
      when .i32x4_extract_lane?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.i32(v.i32(lane)))
      when .i32x4_replace_lane?
        val = @operand_stack.pop_i32.unsafe_as(UInt32)
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(v.with_u32(lane, val)))
      when .i64x2_extract_lane?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.i64(v.i64(lane)))
      when .i64x2_replace_lane?
        val = @operand_stack.pop_i64.unsafe_as(UInt64)
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(v.with_u64(lane, val)))
      when .f32x4_extract_lane?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.f32(v.f32(lane)))
      when .f32x4_replace_lane?
        val = @operand_stack.pop_f32
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(v.with_f32(lane, val)))
      when .f64x2_extract_lane?
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.f64(v.f64(lane)))
      when .f64x2_replace_lane?
        val = @operand_stack.pop_f64
        v = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(v.with_f64(lane, val)))
      else
        raise "Unimplemented SIMD lane instruction: #{instr.simd_opcode}"
      end
    end

    # Execute SIMD memory load/store instructions
    private def execute_simd_mem(instr : AST::SimdMemInstruction) : Nil
      memory_addrs = @memory_addrs || raise Error::InvalidMemoryIndex.new(instr.memarg.mem_idx)
      raise Error::InvalidMemoryIndex.new(instr.memarg.mem_idx) if instr.memarg.mem_idx >= memory_addrs.size
      memory = @store.memory(memory_addrs[instr.memarg.mem_idx])
      offset = instr.memarg.offset

      case instr.simd_opcode
      when .v128_load?
        addr = pop_memory_addr(memory, offset, 16_u32)
        @operand_stack.push(Value.v128(memory.read_v128(addr)))
      when .v128_store?
        val = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 16_u32)
        memory.write_v128(addr, val)
      when .v128_load8x8_s?
        addr = pop_memory_addr(memory, offset, 8_u32)
        raw = memory.read_i64(addr).unsafe_as(UInt64)
        res = V128.build_i16 { |i| ((raw >> (i * 8)) & 0xFF_u64).to_u8.unsafe_as(Int8).to_i16 }
        @operand_stack.push(Value.v128(res))
      when .v128_load8x8_u?
        addr = pop_memory_addr(memory, offset, 8_u32)
        raw = memory.read_i64(addr).unsafe_as(UInt64)
        res = V128.build_u16 { |i| ((raw >> (i * 8)) & 0xFF_u64).to_u16 }
        @operand_stack.push(Value.v128(res))
      when .v128_load16x4_s?
        addr = pop_memory_addr(memory, offset, 8_u32)
        raw = memory.read_i64(addr).unsafe_as(UInt64)
        res = V128.build_i32 { |i| ((raw >> (i * 16)) & 0xFFFF_u64).to_u16.unsafe_as(Int16).to_i32 }
        @operand_stack.push(Value.v128(res))
      when .v128_load16x4_u?
        addr = pop_memory_addr(memory, offset, 8_u32)
        raw = memory.read_i64(addr).unsafe_as(UInt64)
        res = V128.build_u32 { |i| ((raw >> (i * 16)) & 0xFFFF_u64).to_u32 }
        @operand_stack.push(Value.v128(res))
      when .v128_load32x2_s?
        addr = pop_memory_addr(memory, offset, 8_u32)
        raw = memory.read_i64(addr).unsafe_as(UInt64)
        lo = (raw & 0xFFFF_FFFF_u64).to_u32.unsafe_as(Int32).to_i64
        hi = (raw >> 32).to_u32.unsafe_as(Int32).to_i64
        @operand_stack.push(Value.v128(V128.new(lo.unsafe_as(UInt64), hi.unsafe_as(UInt64))))
      when .v128_load32x2_u?
        addr = pop_memory_addr(memory, offset, 8_u32)
        raw = memory.read_i64(addr).unsafe_as(UInt64)
        @operand_stack.push(Value.v128(V128.new(raw & 0xFFFF_FFFF_u64, raw >> 32)))
      when .v128_load8_splat?
        addr = pop_memory_addr(memory, offset, 1_u32)
        @operand_stack.push(Value.v128(V128.splat_i8(memory.read_byte(addr).unsafe_as(Int8))))
      when .v128_load16_splat?
        addr = pop_memory_addr(memory, offset, 2_u32)
        @operand_stack.push(Value.v128(V128.splat_i16(memory.read_i32_16s(addr).to_i16)))
      when .v128_load32_splat?
        addr = pop_memory_addr(memory, offset, 4_u32)
        @operand_stack.push(Value.v128(V128.splat_i32(memory.read_i32(addr))))
      when .v128_load64_splat?
        addr = pop_memory_addr(memory, offset, 8_u32)
        @operand_stack.push(Value.v128(V128.splat_i64(memory.read_i64(addr))))
      when .v128_load32_zero?
        addr = pop_memory_addr(memory, offset, 4_u32)
        val = memory.read_i32(addr).unsafe_as(UInt32).to_u64
        @operand_stack.push(Value.v128(V128.new(val, 0_u64)))
      when .v128_load64_zero?
        addr = pop_memory_addr(memory, offset, 8_u32)
        val = memory.read_i64(addr).unsafe_as(UInt64)
        @operand_stack.push(Value.v128(V128.new(val, 0_u64)))
      else
        raise "Unimplemented SIMD memory instruction: #{instr.simd_opcode}"
      end
    end

    # Execute SIMD memory lane load/store instructions
    private def execute_simd_mem_lane(instr : AST::SimdMemLaneInstruction) : Nil
      memory_addrs = @memory_addrs || raise Error::InvalidMemoryIndex.new(instr.memarg.mem_idx)
      raise Error::InvalidMemoryIndex.new(instr.memarg.mem_idx) if instr.memarg.mem_idx >= memory_addrs.size
      memory = @store.memory(memory_addrs[instr.memarg.mem_idx])
      offset = instr.memarg.offset
      lane = instr.lane.to_i32

      case instr.simd_opcode
      when .v128_load8_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 1_u32)
        @operand_stack.push(Value.v128(v.with_u8(lane, memory.read_byte(addr))))
      when .v128_load16_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 2_u32)
        @operand_stack.push(Value.v128(v.with_u16(lane, memory.read_i32_16u(addr).to_u16)))
      when .v128_load32_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 4_u32)
        @operand_stack.push(Value.v128(v.with_u32(lane, memory.read_i32(addr).unsafe_as(UInt32))))
      when .v128_load64_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 8_u32)
        @operand_stack.push(Value.v128(v.with_u64(lane, memory.read_i64(addr).unsafe_as(UInt64))))
      when .v128_store8_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 1_u32)
        memory.write_byte(addr, v.u8(lane))
      when .v128_store16_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 2_u32)
        memory.write_i32_16(addr, v.u16(lane).to_i32)
      when .v128_store32_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 4_u32)
        memory.write_i32(addr, v.i32(lane))
      when .v128_store64_lane?
        v = @operand_stack.pop_v128
        addr = pop_memory_addr(memory, offset, 8_u32)
        memory.write_i64(addr, v.i64(lane))
      else
        raise "Unimplemented SIMD mem lane instruction: #{instr.simd_opcode}"
      end
    end

    # Execute simple SIMD & Relaxed SIMD instructions
    private def execute_simd(instr : AST::SimdInstruction) : Nil
      case instr.simd_opcode
      # Swizzle & Splat
      when .i8x16_swizzle?, .i8x16_relaxed_swizzle?
        s = @operand_stack.pop_v128
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| idx = s.u8(i); idx < 16 ? a.u8(idx) : 0_u8 }))
      when .i8x16_splat?
        @operand_stack.push(Value.v128(V128.splat_i8(@operand_stack.pop_i32.to_i8!)))
      when .i16x8_splat?
        @operand_stack.push(Value.v128(V128.splat_i16(@operand_stack.pop_i32.to_i16!)))
      when .i32x4_splat?
        @operand_stack.push(Value.v128(V128.splat_i32(@operand_stack.pop_i32)))
      when .i64x2_splat?
        @operand_stack.push(Value.v128(V128.splat_i64(@operand_stack.pop_i64)))
      when .f32x4_splat?
        @operand_stack.push(Value.v128(V128.splat_f32(@operand_stack.pop_f32)))
      when .f64x2_splat?
        @operand_stack.push(Value.v128(V128.splat_f64(@operand_stack.pop_f64)))
        # Bitwise
      when .v128_not?
        @operand_stack.push(Value.v128(@operand_stack.pop_v128.bit_not))
      when .v128_and?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(a.bit_and(b)))
      when .v128_andnot?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(a.bit_andnot(b)))
      when .v128_or?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(a.bit_or(b)))
      when .v128_xor?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(a.bit_xor(b)))
      when .v128_bitselect?
        c = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(a.bitselect(b, c)))
      when .v128_any_true?
        @operand_stack.push(Value.i32(@operand_stack.pop_v128.any_true? ? 1 : 0))
        # i8x16 comparisons
      when .i8x16_eq?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) == b.u8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_ne?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) != b.u8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_lt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.i8(i) < b.i8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_lt_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) < b.u8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_gt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.i8(i) > b.i8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_gt_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) > b.u8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_le_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.i8(i) <= b.i8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_le_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) <= b.u8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_ge_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.i8(i) >= b.i8(i) ? 0xFF_u8 : 0_u8 }))
      when .i8x16_ge_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) >= b.u8(i) ? 0xFF_u8 : 0_u8 }))

        # i16x8 comparisons
      when .i16x8_eq?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) == b.u16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_ne?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) != b.u16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_lt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.i16(i) < b.i16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_lt_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) < b.u16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_gt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.i16(i) > b.i16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_gt_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) > b.u16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_le_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.i16(i) <= b.i16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_le_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) <= b.u16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_ge_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.i16(i) >= b.i16(i) ? 0xFFFF_u16 : 0_u16 }))
      when .i16x8_ge_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) >= b.u16(i) ? 0xFFFF_u16 : 0_u16 }))

        # i32x4 comparisons
      when .i32x4_eq?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) == b.u32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_ne?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) != b.u32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_lt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.i32(i) < b.i32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_lt_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) < b.u32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_gt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.i32(i) > b.i32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_gt_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) > b.u32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_le_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.i32(i) <= b.i32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_le_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) <= b.u32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_ge_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.i32(i) >= b.i32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .i32x4_ge_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) >= b.u32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))

        # i64x2 comparisons
      when .i64x2_eq?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u64(i) == b.u64(i) ? UInt64::MAX : 0_u64 }))
      when .i64x2_ne?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u64(i) != b.u64(i) ? UInt64::MAX : 0_u64 }))
      when .i64x2_lt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.i64(i) < b.i64(i) ? UInt64::MAX : 0_u64 }))
      when .i64x2_gt_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.i64(i) > b.i64(i) ? UInt64::MAX : 0_u64 }))
      when .i64x2_le_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.i64(i) <= b.i64(i) ? UInt64::MAX : 0_u64 }))
      when .i64x2_ge_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.i64(i) >= b.i64(i) ? UInt64::MAX : 0_u64 }))

        # f32x4 comparisons
      when .f32x4_eq?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.f32(i) == b.f32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .f32x4_ne?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.f32(i) != b.f32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .f32x4_lt?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.f32(i) < b.f32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .f32x4_gt?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.f32(i) > b.f32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .f32x4_le?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.f32(i) <= b.f32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))
      when .f32x4_ge?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.f32(i) >= b.f32(i) ? 0xFFFF_FFFF_u32 : 0_u32 }))

        # f64x2 comparisons
      when .f64x2_eq?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.f64(i) == b.f64(i) ? UInt64::MAX : 0_u64 }))
      when .f64x2_ne?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.f64(i) != b.f64(i) ? UInt64::MAX : 0_u64 }))
      when .f64x2_lt?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.f64(i) < b.f64(i) ? UInt64::MAX : 0_u64 }))
      when .f64x2_gt?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.f64(i) > b.f64(i) ? UInt64::MAX : 0_u64 }))
      when .f64x2_le?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.f64(i) <= b.f64(i) ? UInt64::MAX : 0_u64 }))
      when .f64x2_ge?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.f64(i) >= b.f64(i) ? UInt64::MAX : 0_u64 }))

        # i8x16 ops
      when .i8x16_abs?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| v = a.i8(i); v < 0 ? (0_i8 &- v) : v }))
      when .i8x16_neg?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| 0_i8 &- a.i8(i) }))
      when .i8x16_popcnt?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i).popcount.to_u8 }))
      when .i8x16_all_true?
        a = @operand_stack.pop_v128
        res = (0...16).all? { |i| a.u8(i) != 0 } ? 1 : 0
        @operand_stack.push(Value.i32(res))
      when .i8x16_bitmask?
        a = @operand_stack.pop_v128
        mask = 0_i32
        16.times { |i| mask |= (1_i32 << i) if (a.u8(i) & 0x80_u8) != 0 }
        @operand_stack.push(Value.i32(mask))
      when .i8x16_narrow_i16x8_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| i < 8 ? sat_i8(a.i16(i).to_i32) : sat_i8(b.i16(i - 8).to_i32) }))
      when .i8x16_narrow_i16x8_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| i < 8 ? sat_u8(a.i16(i).to_i32) : sat_u8(b.i16(i - 8).to_i32) }))
      when .i8x16_shl?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 7_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| (a.u8(i).to_u32 << s).to_u8! }))
      when .i8x16_shr_s?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 7_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| (a.i8(i).to_i32 >> s).to_i8! }))
      when .i8x16_shr_u?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 7_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| (a.u8(i) >> s) }))
      when .i8x16_add?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) &+ b.u8(i) }))
      when .i8x16_add_sat_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| sat_i8(a.i8(i).to_i32 + b.i8(i).to_i32) }))
      when .i8x16_add_sat_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| sat_u8(a.u8(i).to_i32 + b.u8(i).to_i32) }))
      when .i8x16_sub?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| a.u8(i) &- b.u8(i) }))
      when .i8x16_sub_sat_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| sat_i8(a.i8(i).to_i32 - b.i8(i).to_i32) }))
      when .i8x16_sub_sat_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| sat_u8(a.u8(i).to_i32 - b.u8(i).to_i32) }))
      when .i8x16_min_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| Math.min(a.i8(i), b.i8(i)) }))
      when .i8x16_min_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| Math.min(a.u8(i), b.u8(i)) }))
      when .i8x16_max_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i8 { |i| Math.max(a.i8(i), b.i8(i)) }))
      when .i8x16_max_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| Math.max(a.u8(i), b.u8(i)) }))
      when .i8x16_avgr_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| ((a.u8(i).to_u16 + b.u8(i).to_u16 + 1_u16) >> 1).to_u8 }))

        # extadd_pairwise
      when .i16x8_extadd_pairwise_i8x16_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| a.i8(2 * i).to_i16 + a.i8(2 * i + 1).to_i16 }))
      when .i16x8_extadd_pairwise_i8x16_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u8(2 * i).to_u16 + a.u8(2 * i + 1).to_u16 }))
      when .i32x4_extadd_pairwise_i16x8_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| a.i16(2 * i).to_i32 + a.i16(2 * i + 1).to_i32 }))
      when .i32x4_extadd_pairwise_i16x8_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u16(2 * i).to_u32 + a.u16(2 * i + 1).to_u32 }))

        # i16x8 ops
      when .i16x8_abs?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| v = a.i16(i); v < 0 ? (0_i16 &- v) : v }))
      when .i16x8_neg?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| 0_i16 &- a.i16(i) }))
      when .i16x8_q15mulr_sat_s?, .i16x8_relaxed_q15mulr_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| sat_i16((a.i16(i).to_i32 * b.i16(i).to_i32 + 0x4000) >> 15) }))
      when .i16x8_all_true?
        a = @operand_stack.pop_v128
        res = (0...8).all? { |i| a.u16(i) != 0 } ? 1 : 0
        @operand_stack.push(Value.i32(res))
      when .i16x8_bitmask?
        a = @operand_stack.pop_v128
        mask = 0_i32
        8.times { |i| mask |= (1_i32 << i) if (a.u16(i) & 0x8000_u16) != 0 }
        @operand_stack.push(Value.i32(mask))
      when .i16x8_narrow_i32x4_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| i < 4 ? sat_i16(a.i32(i)) : sat_i16(b.i32(i - 4)) }))
      when .i16x8_narrow_i32x4_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| i < 4 ? sat_u16(a.i32(i)) : sat_u16(b.i32(i - 4)) }))
      when .i16x8_extend_low_i8x16_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| a.i8(i).to_i16 }))
      when .i16x8_extend_high_i8x16_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| a.i8(i + 8).to_i16 }))
      when .i16x8_extend_low_i8x16_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u8(i).to_u16 }))
      when .i16x8_extend_high_i8x16_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u8(i + 8).to_u16 }))
      when .i16x8_shl?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 15_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| (a.u16(i).to_u32 << s).to_u16! }))
      when .i16x8_shr_s?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 15_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| (a.i16(i).to_i32 >> s).to_i16! }))
      when .i16x8_shr_u?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 15_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) >> s }))
      when .i16x8_add?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) &+ b.u16(i) }))
      when .i16x8_add_sat_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| sat_i16(a.i16(i).to_i32 + b.i16(i).to_i32) }))
      when .i16x8_add_sat_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| sat_u16(a.u16(i).to_i32 + b.u16(i).to_i32) }))
      when .i16x8_sub?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) &- b.u16(i) }))
      when .i16x8_sub_sat_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| sat_i16(a.i16(i).to_i32 - b.i16(i).to_i32) }))
      when .i16x8_sub_sat_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| sat_u16(a.u16(i).to_i32 - b.u16(i).to_i32) }))
      when .i16x8_mul?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u16(i) &* b.u16(i) }))
      when .i16x8_min_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| Math.min(a.i16(i), b.i16(i)) }))
      when .i16x8_min_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| Math.min(a.u16(i), b.u16(i)) }))
      when .i16x8_max_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| Math.max(a.i16(i), b.i16(i)) }))
      when .i16x8_max_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| Math.max(a.u16(i), b.u16(i)) }))
      when .i16x8_avgr_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| ((a.u16(i).to_u32 + b.u16(i).to_u32 + 1_u32) >> 1).to_u16 }))
      when .i16x8_extmul_low_i8x16_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| a.i8(i).to_i16 &* b.i8(i).to_i16 }))
      when .i16x8_extmul_high_i8x16_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 { |i| a.i8(i + 8).to_i16 &* b.i8(i + 8).to_i16 }))
      when .i16x8_extmul_low_i8x16_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u8(i).to_u16 &* b.u8(i).to_u16 }))
      when .i16x8_extmul_high_i8x16_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| a.u8(i + 8).to_u16 &* b.u8(i + 8).to_u16 }))

        # i32x4 ops
      when .i32x4_abs?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| v = a.i32(i); v < 0 ? (0_i32 &- v) : v }))
      when .i32x4_neg?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| 0_i32 &- a.i32(i) }))
      when .i32x4_all_true?
        a = @operand_stack.pop_v128
        res = (0...4).all? { |i| a.u32(i) != 0 } ? 1 : 0
        @operand_stack.push(Value.i32(res))
      when .i32x4_bitmask?
        a = @operand_stack.pop_v128
        mask = 0_i32
        4.times { |i| mask |= (1_i32 << i) if (a.u32(i) & 0x8000_0000_u32) != 0 }
        @operand_stack.push(Value.i32(mask))
      when .i32x4_extend_low_i16x8_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| a.i16(i).to_i32 }))
      when .i32x4_extend_high_i16x8_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| a.i16(i + 4).to_i32 }))
      when .i32x4_extend_low_i16x8_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u16(i).to_u32 }))
      when .i32x4_extend_high_i16x8_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u16(i + 4).to_u32 }))
      when .i32x4_shl?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 31_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) << s }))
      when .i32x4_shr_s?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 31_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| a.i32(i) >> s }))
      when .i32x4_shr_u?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 31_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) >> s }))
      when .i32x4_add?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) &+ b.u32(i) }))
      when .i32x4_sub?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) &- b.u32(i) }))
      when .i32x4_mul?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) &* b.u32(i) }))
      when .i32x4_min_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| Math.min(a.i32(i), b.i32(i)) }))
      when .i32x4_min_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| Math.min(a.u32(i), b.u32(i)) }))
      when .i32x4_max_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| Math.max(a.i32(i), b.i32(i)) }))
      when .i32x4_max_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| Math.max(a.u32(i), b.u32(i)) }))
      when .i32x4_dot_i16x8_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 do |i|
          (a.i16(2 * i).to_i32 &* b.i16(2 * i).to_i32) &+ (a.i16(2 * i + 1).to_i32 &* b.i16(2 * i + 1).to_i32)
        end))
      when .i32x4_extmul_low_i16x8_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| a.i16(i).to_i32 &* b.i16(i).to_i32 }))
      when .i32x4_extmul_high_i16x8_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| a.i16(i + 4).to_i32 &* b.i16(i + 4).to_i32 }))
      when .i32x4_extmul_low_i16x8_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u16(i).to_u32 &* b.u16(i).to_u32 }))
      when .i32x4_extmul_high_i16x8_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u16(i + 4).to_u32 &* b.u16(i + 4).to_u32 }))

        # i64x2 ops
      when .i64x2_abs?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| v = a.i64(i); v < 0 ? (0_i64 &- v) : v }))
      when .i64x2_neg?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| 0_i64 &- a.i64(i) }))
      when .i64x2_all_true?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.i32((a.lo != 0_u64 && a.hi != 0_u64) ? 1 : 0))
      when .i64x2_bitmask?
        a = @operand_stack.pop_v128
        mask = 0_i32
        mask |= 1 if (a.lo & 0x8000_0000_0000_0000_u64) != 0
        mask |= 2 if (a.hi & 0x8000_0000_0000_0000_u64) != 0
        @operand_stack.push(Value.i32(mask))
      when .i64x2_extend_low_i32x4_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| a.i32(i).to_i64 }))
      when .i64x2_extend_high_i32x4_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| a.i32(i + 2).to_i64 }))
      when .i64x2_extend_low_i32x4_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u32(i).to_u64 }))
      when .i64x2_extend_high_i32x4_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u32(i + 2).to_u64 }))
      when .i64x2_shl?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 63_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u64(i) << s }))
      when .i64x2_shr_s?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 63_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| a.i64(i) >> s }))
      when .i64x2_shr_u?
        s = (@operand_stack.pop_i32.unsafe_as(UInt32) & 63_u32).to_i32; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u64(i) >> s }))
      when .i64x2_add?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.new(a.lo &+ b.lo, a.hi &+ b.hi)))
      when .i64x2_sub?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.new(a.lo &- b.lo, a.hi &- b.hi)))
      when .i64x2_mul?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.new(a.lo &* b.lo, a.hi &* b.hi)))
      when .i64x2_extmul_low_i32x4_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| a.i32(i).to_i64 &* b.i32(i).to_i64 }))
      when .i64x2_extmul_high_i32x4_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i64 { |i| a.i32(i + 2).to_i64 &* b.i32(i + 2).to_i64 }))
      when .i64x2_extmul_low_i32x4_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u32(i).to_u64 &* b.u32(i).to_u64 }))
      when .i64x2_extmul_high_i32x4_u?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| a.u32(i + 2).to_u64 &* b.u32(i + 2).to_u64 }))

        # f32x4 ops
      when .f32x4_ceil?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| x = a.f32(i); x.nan? ? Float32::NAN : x.ceil }))
      when .f32x4_floor?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| x = a.f32(i); x.nan? ? Float32::NAN : x.floor }))
      when .f32x4_trunc?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| x = a.f32(i); x.nan? ? Float32::NAN : x.trunc }))
      when .f32x4_nearest?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| simd_f32_nearest(a.f32(i)) }))
      when .f32x4_abs?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) & 0x7FFF_FFFF_u32 }))
      when .f32x4_neg?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| a.u32(i) ^ 0x8000_0000_u32 }))
      when .f32x4_sqrt?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| Math.sqrt(a.f32(i)) }))
      when .f32x4_add?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.f32(i) + b.f32(i) }))
      when .f32x4_sub?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.f32(i) - b.f32(i) }))
      when .f32x4_mul?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.f32(i) * b.f32(i) }))
      when .f32x4_div?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.f32(i) / b.f32(i) }))
      when .f32x4_min?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| simd_f32_min(a.f32(i), b.f32(i)) }))
      when .f32x4_max?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| simd_f32_max(a.f32(i), b.f32(i)) }))
      when .f32x4_pmin?, .f32x4_relaxed_min?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| fa = a.f32(i); fb = b.f32(i); fb < fa ? fb : fa }))
      when .f32x4_pmax?, .f32x4_relaxed_max?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| fa = a.f32(i); fb = b.f32(i); fa < fb ? fb : fa }))

        # f64x2 ops
      when .f64x2_ceil?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| x = a.f64(i); x.nan? ? Float64::NAN : x.ceil }))
      when .f64x2_floor?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| x = a.f64(i); x.nan? ? Float64::NAN : x.floor }))
      when .f64x2_trunc?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| x = a.f64(i); x.nan? ? Float64::NAN : x.trunc }))
      when .f64x2_nearest?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| simd_f64_nearest(a.f64(i)) }))
      when .f64x2_abs?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.new(a.lo & 0x7FFF_FFFF_FFFF_FFFF_u64, a.hi & 0x7FFF_FFFF_FFFF_FFFF_u64)))
      when .f64x2_neg?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.new(a.lo ^ 0x8000_0000_0000_0000_u64, a.hi ^ 0x8000_0000_0000_0000_u64)))
      when .f64x2_sqrt?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| Math.sqrt(a.f64(i)) }))
      when .f64x2_add?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.f64(i) + b.f64(i) }))
      when .f64x2_sub?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.f64(i) - b.f64(i) }))
      when .f64x2_mul?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.f64(i) * b.f64(i) }))
      when .f64x2_div?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.f64(i) / b.f64(i) }))
      when .f64x2_min?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| simd_f64_min(a.f64(i), b.f64(i)) }))
      when .f64x2_max?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| simd_f64_max(a.f64(i), b.f64(i)) }))
      when .f64x2_pmin?, .f64x2_relaxed_min?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| fa = a.f64(i); fb = b.f64(i); fb < fa ? fb : fa }))
      when .f64x2_pmax?, .f64x2_relaxed_max?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| fa = a.f64(i); fb = b.f64(i); fa < fb ? fb : fa }))

        # Conversions
      when .f32x4_demote_f64x2_zero?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 do |i|
          if i < 2
            x = a.f64(i)
            x.nan? ? Float32::NAN : x.to_f32!
          else
            0.0_f32
          end
        end))
      when .f64x2_promote_low_f32x4?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.f32(i).to_f64 }))
      when .i32x4_trunc_sat_f32x4_s?, .i32x4_relaxed_trunc_f32x4_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| simd_trunc_sat_f32_s(a.f32(i)) }))
      when .i32x4_trunc_sat_f32x4_u?, .i32x4_relaxed_trunc_f32x4_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| simd_trunc_sat_f32_u(a.f32(i)) }))
      when .f32x4_convert_i32x4_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.i32(i).to_f32 }))
      when .f32x4_convert_i32x4_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.u32(i).to_f32 }))
      when .i32x4_trunc_sat_f64x2_s_zero?, .i32x4_relaxed_trunc_f64x2_s_zero?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 { |i| i < 2 ? simd_trunc_sat_f64_s(a.f64(i)) : 0_i32 }))
      when .i32x4_trunc_sat_f64x2_u_zero?, .i32x4_relaxed_trunc_f64x2_u_zero?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| i < 2 ? simd_trunc_sat_f64_u(a.f64(i)) : 0_u32 }))
      when .f64x2_convert_low_i32x4_s?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.i32(i).to_f64 }))
      when .f64x2_convert_low_i32x4_u?
        a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.u32(i).to_f64 }))

        # Relaxed SIMD specific ops
      when .f32x4_relaxed_madd?
        c = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| a.f32(i) * b.f32(i) + c.f32(i) }))
      when .f32x4_relaxed_nmadd?
        c = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f32 { |i| -(a.f32(i) * b.f32(i)) + c.f32(i) }))
      when .f64x2_relaxed_madd?
        c = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| a.f64(i) * b.f64(i) + c.f64(i) }))
      when .f64x2_relaxed_nmadd?
        c = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_f64 { |i| -(a.f64(i) * b.f64(i)) + c.f64(i) }))
      when .i8x16_relaxed_laneselect?
        m = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u8 { |i| (m.u8(i) & 0x80_u8) != 0 ? a.u8(i) : b.u8(i) }))
      when .i16x8_relaxed_laneselect?
        m = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u16 { |i| (m.u16(i) & 0x8000_u16) != 0 ? a.u16(i) : b.u16(i) }))
      when .i32x4_relaxed_laneselect?
        m = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u32 { |i| (m.u32(i) & 0x8000_0000_u32) != 0 ? a.u32(i) : b.u32(i) }))
      when .i64x2_relaxed_laneselect?
        m = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_u64 { |i| (m.u64(i) & 0x8000_0000_0000_0000_u64) != 0 ? a.u64(i) : b.u64(i) }))
      when .i16x8_relaxed_dot_i8x16_i7x16_s?
        b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i16 do |i|
          (a.i8(2 * i).to_i16 &* b.i8(2 * i).to_i16) &+ (a.i8(2 * i + 1).to_i16 &* b.i8(2 * i + 1).to_i16)
        end))
      when .i32x4_relaxed_dot_i8x16_i7x16_add_s?
        c = @operand_stack.pop_v128; b = @operand_stack.pop_v128; a = @operand_stack.pop_v128
        @operand_stack.push(Value.v128(V128.build_i32 do |i|
          acc = c.i32(i)
          4.times do |k|
            acc = acc &+ (a.i8(4 * i + k).to_i32 &* b.i8(4 * i + k).to_i32)
          end
          acc
        end))
      else
        raise "Unimplemented SIMD instruction: #{instr.simd_opcode}"
      end
    end
  end
end
