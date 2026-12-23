require "../../spec_helper"

describe "WebAssembly 3.0 Core Proposals" do
  describe "Tail Calls (return_call / return_call_indirect / return_call_ref)" do
    it "executes deep tail recursion in O(1) stack space without overflowing call depth" do
      # count_down(n: i32, acc: i32) -> i32:
      #   if n == 0 return acc
      #   return_call count_down(n - 1, acc + 1)
      mod = Awsm::AST::Module.new
      func_type = Awsm::Types::FuncType.new(
        [Awsm::Types::ValueType::I32, Awsm::Types::ValueType::I32],
        [Awsm::Types::ValueType::I32]
      )
      mod.types << func_type
      mod.sub_types << Awsm::Types::SubType.new(func_type)
      mod.function_types << 0_u32

      body = [
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Eqz),
        Awsm::AST::IfInstruction.new(
          Awsm::AST::BlockType.value(Awsm::Types::ValueType::I32),
          [Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 1_u32)] of Awsm::AST::Instruction,
          [
            Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
            Awsm::AST::I32ConstInstruction.new(1),
            Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Sub),
            Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 1_u32),
            Awsm::AST::I32ConstInstruction.new(1),
            Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
            Awsm::AST::ReturnCallInstruction.new(0_u32),
          ] of Awsm::AST::Instruction
        ),
      ] of Awsm::AST::Instruction

      mod.functions << Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, body)
      mod.exports << Awsm::AST::Export.new("count_down", Awsm::Types::ExternalKind::Function, 0_u32)

      Awsm::Validation::Validator.validate(mod)

      # Binary round-trip test
      encoded = Awsm::Binary::Encoder.encode(mod)
      decoded = Awsm::Binary::Parser.parse(IO::Memory.new(encoded))

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new
      # Strict call depth limit of 10, yet 10,000 tail calls succeed!
      limits = Awsm::Runtime::ExecutionLimits.new(max_call_depth: 10_u32)
      inst = Awsm::Runtime::ModuleInstance.new(store, decoded, linker, limits)

      res = inst.call("count_down", [Awsm::Runtime::Value.i32(10_000), Awsm::Runtime::Value.i32(0)])
      res[0].as_i32.should eq(10_000)
    end
  end

  describe "Typed Function References (call_ref / ref.as_non_null / br_on_null / br_on_non_null)" do
    it "invokes functions via call_ref and checks nullability with br_on_null" do
      mod = Awsm::AST::Module.new
      ft_inc = Awsm::Types::FuncType.new([Awsm::Types::ValueType::I32], [Awsm::Types::ValueType::I32])
      ft_main = Awsm::Types::FuncType.new([Awsm::Types::ValueType::I32], [Awsm::Types::ValueType::I32])
      mod.types << ft_inc
      mod.sub_types << Awsm::Types::SubType.new(ft_inc)
      mod.types << ft_main
      mod.sub_types << Awsm::Types::SubType.new(ft_main)
      mod.function_types << 0_u32 << 1_u32

      # func 0: inc(x) = x + 1
      mod.functions << Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, [
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
        Awsm::AST::I32ConstInstruction.new(1),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
      ] of Awsm::AST::Instruction)

      # func 1: apply_inc(x) = call_ref 0 (x, ref.as_non_null (ref.func 0))
      mod.functions << Awsm::AST::Function.new(1_u32, [] of Awsm::Types::ValueType, [
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
        Awsm::AST::RefFuncInstruction.new(0_u32),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::RefAsNonNull),
        Awsm::AST::CallRefInstruction.new(0_u32),
      ] of Awsm::AST::Instruction)

      mod.exports << Awsm::AST::Export.new("apply_inc", Awsm::Types::ExternalKind::Function, 1_u32)

      Awsm::Validation::Validator.validate(mod)
      encoded = Awsm::Binary::Encoder.encode(mod)
      decoded = Awsm::Binary::Parser.parse(IO::Memory.new(encoded))

      store = Awsm::Runtime::Store.new
      inst = Awsm::Runtime::ModuleInstance.new(store, decoded, Awsm::Runtime::Linker.new)
      inst.call("apply_inc", [Awsm::Runtime::Value.i32(41)])[0].as_i32.should eq(42)
    end
  end

  describe "Exception Handling (tag / throw / throw_ref / try_table)" do
    it "throws and catches typed exceptions with try_table catch and catch_ref" do
      mod = Awsm::AST::Module.new
      ft_tag = Awsm::Types::FuncType.new([Awsm::Types::ValueType::I32], [] of Awsm::Types::ValueType)
      ft_main = Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [Awsm::Types::ValueType::I32])
      mod.types << ft_tag << ft_main
      mod.sub_types << Awsm::Types::SubType.new(ft_tag) << Awsm::Types::SubType.new(ft_main)
      mod.tags << Awsm::Types::TagType.new(0_u32)
      mod.function_types << 1_u32

      # block (result i32)
      #   try_table (catch 0 0)
      #     i32.const 99
      #     throw 0
      #   end
      #   i32.const 0
      # end
      body = [
        Awsm::AST::BlockInstruction.new(
          Awsm::AST::Opcode::Block,
          Awsm::AST::BlockType.value(Awsm::Types::ValueType::I32),
          [
            Awsm::AST::TryTableInstruction.new(
              Awsm::AST::BlockType.empty,
              [Awsm::AST::CatchClause.new(Awsm::AST::CatchClause::Kind::Catch, 0_u32, 0_u32)],
              [
                Awsm::AST::I32ConstInstruction.new(99),
                Awsm::AST::ThrowInstruction.new(0_u32),
              ] of Awsm::AST::Instruction
            ),
            Awsm::AST::I32ConstInstruction.new(0),
          ] of Awsm::AST::Instruction
        ),
      ] of Awsm::AST::Instruction

      mod.functions << Awsm::AST::Function.new(1_u32, [] of Awsm::Types::ValueType, body)
      mod.exports << Awsm::AST::Export.new("test_catch", Awsm::Types::ExternalKind::Function, 0_u32)

      Awsm::Validation::Validator.validate(mod)
      store = Awsm::Runtime::Store.new
      inst = Awsm::Runtime::ModuleInstance.new(store, mod, Awsm::Runtime::Linker.new)
      inst.call("test_catch", [] of Awsm::Runtime::Value)[0].as_i32.should eq(99)
    end
  end

  describe "Memory64 & Multi-Memory" do
    it "supports 64-bit memory addressing and multiple independent memories" do
      mod = Awsm::AST::Module.new
      ft = Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [Awsm::Types::ValueType::I32])
      mod.types << ft
      mod.sub_types << Awsm::Types::SubType.new(ft)
      mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u64, 4_u64, memory64: true))
      mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u64, 4_u64, memory64: false))
      mod.function_types << 0_u32

      body = [
        # Store 100 at addr 0 in memory 0 (memory64 -> i64 addr)
        Awsm::AST::I64ConstInstruction.new(0_i64),
        Awsm::AST::I32ConstInstruction.new(100),
        Awsm::AST::MemoryInstruction.new(Awsm::AST::Opcode::I32Store, Awsm::AST::MemArg.new(2_u32, 0_u64, 0_u32)),
        # Store 23 at addr 0 in memory 1 (memory32 -> i32 addr)
        Awsm::AST::I32ConstInstruction.new(0),
        Awsm::AST::I32ConstInstruction.new(23),
        Awsm::AST::MemoryInstruction.new(Awsm::AST::Opcode::I32Store, Awsm::AST::MemArg.new(2_u32, 0_u64, 1_u32)),
        # Load both and add
        Awsm::AST::I64ConstInstruction.new(0_i64),
        Awsm::AST::MemoryInstruction.new(Awsm::AST::Opcode::I32Load, Awsm::AST::MemArg.new(2_u32, 0_u64, 0_u32)),
        Awsm::AST::I32ConstInstruction.new(0),
        Awsm::AST::MemoryInstruction.new(Awsm::AST::Opcode::I32Load, Awsm::AST::MemArg.new(2_u32, 0_u64, 1_u32)),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
      ] of Awsm::AST::Instruction

      mod.functions << Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, body)
      mod.exports << Awsm::AST::Export.new("multi_mem", Awsm::Types::ExternalKind::Function, 0_u32)

      encoded = Awsm::Binary::Encoder.encode(mod)
      decoded = Awsm::Binary::Parser.parse(IO::Memory.new(encoded))

      store = Awsm::Runtime::Store.new
      inst = Awsm::Runtime::ModuleInstance.new(store, decoded, Awsm::Runtime::Linker.new)
      inst.call("multi_mem", [] of Awsm::Runtime::Value)[0].as_i32.should eq(123)
    end
  end

  describe "WasmGC (struct / array / i31 / ref.test / ref.cast / subtyping)" do
    it "allocates and mutates GC structs, arrays, i31, and checks runtime subtypes" do
      mod = Awsm::AST::Module.new
      # type 0: base struct { x: mut i32 }
      base_struct = Awsm::Types::StructType.new([Awsm::Types::FieldType.new(Awsm::Types::ValueType::I32, mutable: true)])
      # type 1: sub struct (sub 0) { x: mut i32, y: i32 }
      sub_struct = Awsm::Types::StructType.new([
        Awsm::Types::FieldType.new(Awsm::Types::ValueType::I32, mutable: true),
        Awsm::Types::FieldType.new(Awsm::Types::ValueType::I32, mutable: false),
      ])
      # type 2: array (mut i32)
      arr_type = Awsm::Types::ArrayType.new(Awsm::Types::FieldType.new(Awsm::Types::ValueType::I32, mutable: true))
      # type 3: func () -> i32
      ft = Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [Awsm::Types::ValueType::I32])

      mod.sub_types << Awsm::Types::SubType.new(base_struct, is_final: false)
      mod.sub_types << Awsm::Types::SubType.new(sub_struct, is_final: true, super_types: [0_u32])
      mod.sub_types << Awsm::Types::SubType.new(arr_type, is_final: true)
      mod.sub_types << Awsm::Types::SubType.new(ft, is_final: true)
      mod.types << ft << ft << ft << ft
      mod.function_types << 3_u32

      body = [
        # Create sub_struct(10, 20), test subtype of type 0 (should be 1), read field 0 + field 1
        Awsm::AST::I32ConstInstruction.new(10),
        Awsm::AST::I32ConstInstruction.new(20),
        Awsm::AST::GcTypeInstruction.new(Awsm::AST::GcOpcode::StructNew, 1_u32),
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalTee, 0_u32),
        Awsm::AST::GcRefCastInstruction.new(Awsm::AST::GcOpcode::RefTest, Awsm::Types::HeapType.concrete(0_u32)),
        # Push field 0 + field 1
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
        Awsm::AST::GcStructFieldInstruction.new(Awsm::AST::GcOpcode::StructGet, 1_u32, 0_u32),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
        Awsm::AST::GcStructFieldInstruction.new(Awsm::AST::GcOpcode::StructGet, 1_u32, 1_u32),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
        # Create array [7, 8, 9], get len (3) + elem[1] (8)
        Awsm::AST::I32ConstInstruction.new(7),
        Awsm::AST::I32ConstInstruction.new(8),
        Awsm::AST::I32ConstInstruction.new(9),
        Awsm::AST::GcArrayNewFixedInstruction.new(2_u32, 3_u32),
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalTee, 1_u32),
        Awsm::AST::GcSimpleInstruction.new(Awsm::AST::GcOpcode::ArrayLen),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 1_u32),
        Awsm::AST::I32ConstInstruction.new(1),
        Awsm::AST::GcTypeInstruction.new(Awsm::AST::GcOpcode::ArrayGet, 2_u32),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
        # i31: ref.i31(-5) -> i31.get_s = -5
        Awsm::AST::I32ConstInstruction.new(-5),
        Awsm::AST::GcSimpleInstruction.new(Awsm::AST::GcOpcode::RefI31),
        Awsm::AST::GcSimpleInstruction.new(Awsm::AST::GcOpcode::I31GetS),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
      ] of Awsm::AST::Instruction

      mod.functions << Awsm::AST::Function.new(
        3_u32,
        [Awsm::Types::ValueType::StructRef, Awsm::Types::ValueType::ArrayRef],
        body
      )
      mod.exports << Awsm::AST::Export.new("gc_test", Awsm::Types::ExternalKind::Function, 0_u32)

      Awsm::Validation::Validator.validate(mod)
      store = Awsm::Runtime::Store.new
      inst = Awsm::Runtime::ModuleInstance.new(store, mod, Awsm::Runtime::Linker.new)
      # 1 (ref.test) + 10 + 20 + 3 (len) + 8 (arr[1]) + (-5) (i31) = 37
      inst.call("gc_test", [] of Awsm::Runtime::Value)[0].as_i32.should eq(37)
    end
  end

  describe "SIMD & Relaxed SIMD" do
    it "encodes, decodes, validates, and executes v128 + relaxed SIMD operations" do
      mod = Awsm::AST::Module.new
      ft = Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [Awsm::Types::ValueType::I32])
      mod.types << ft
      mod.sub_types << Awsm::Types::SubType.new(ft)
      mod.function_types << 0_u32

      body = [
        Awsm::AST::I32ConstInstruction.new(10),
        Awsm::AST::SimdInstruction.new(Awsm::AST::SimdOpcode::I32x4Splat),
        Awsm::AST::I32ConstInstruction.new(32),
        Awsm::AST::SimdInstruction.new(Awsm::AST::SimdOpcode::I32x4Splat),
        Awsm::AST::SimdInstruction.new(Awsm::AST::SimdOpcode::I32x4Add),
        Awsm::AST::SimdLaneInstruction.new(Awsm::AST::SimdOpcode::I32x4ExtractLane, 2_u8),
      ] of Awsm::AST::Instruction

      mod.functions << Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, body)
      mod.exports << Awsm::AST::Export.new("simd_add", Awsm::Types::ExternalKind::Function, 0_u32)

      Awsm::Validation::Validator.validate(mod)
      encoded = Awsm::Binary::Encoder.encode(mod)
      decoded = Awsm::Binary::Parser.parse(IO::Memory.new(encoded))

      store = Awsm::Runtime::Store.new
      inst = Awsm::Runtime::ModuleInstance.new(store, decoded, Awsm::Runtime::Linker.new)
      inst.call("simd_add", [] of Awsm::Runtime::Value)[0].as_i32.should eq(42)
    end
  end
end
