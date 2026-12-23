require "../../spec_helper"

describe Awsm::Runtime::ExecutionLimits do
  describe ".unlimited" do
    it "creates unlimited configuration" do
      limits = Awsm::Runtime::ExecutionLimits.unlimited

      limits.max_instructions.should be_nil
      limits.max_call_depth.should be_nil
      limits.max_memory_pages.should be_nil
      limits.max_table_elements.should be_nil
      limits.max_memories.should eq(100)
      limits.max_tables.should eq(100)
    end
  end

  describe ".default" do
    it "creates default production limits" do
      limits = Awsm::Runtime::ExecutionLimits.default

      limits.max_instructions.should eq(100_000_000_u64)
      limits.max_call_depth.should eq(256_u32)
      limits.max_memory_pages.should eq(65536_u32)
      limits.max_table_elements.should eq(10_000_000_u32)
    end
  end

  describe ".strict" do
    it "creates strict limits for untrusted code" do
      limits = Awsm::Runtime::ExecutionLimits.strict

      limits.max_instructions.should eq(1_000_000_u64)
      limits.max_call_depth.should eq(256_u32)
      limits.max_memory_pages.should eq(1024_u32)
      limits.max_table_elements.should eq(10_000_u32)
    end
  end
end

describe "Gas Metering" do
  describe "instruction counting" do
    it "counts executed instructions" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.instruction_count.should eq(0)

      # Create a simple function with a few instructions
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      # i32.const 42, i32.const 1, i32.add, return
      instructions = [
        Awsm::AST::I32ConstInstruction.new(42),
        Awsm::AST::I32ConstInstruction.new(1),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
      ] of Awsm::AST::Instruction

      code = Awsm::AST::Function.new(
        0_u32,
        [] of Awsm::Types::ValueType,
        instructions
      )

      wasm_func = Awsm::Runtime::Store::WasmFunction.new(func_type, code)
      wasm_func.store = store
      func_idx = store.add_function(wasm_func)

      result = executor.call(func_idx, [] of Awsm::Runtime::Value)
      result[0].as_i32.should eq(43)

      # Should have counted all instructions
      executor.instruction_count.should eq(3)
    end

    it "resets instruction counter" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Execute something to increment counter
      executor.operand_stack.push(Awsm::Runtime::Value.i32(1))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(2))

      # Manually increment by executing instructions
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      instructions = [
        Awsm::AST::I32ConstInstruction.new(1),
        Awsm::AST::I32ConstInstruction.new(2),
      ] of Awsm::AST::Instruction

      code = Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, instructions)
      wasm_func = Awsm::Runtime::Store::WasmFunction.new(func_type, code)
      wasm_func.store = store
      func_idx = store.add_function(wasm_func)

      executor.call(func_idx, [] of Awsm::Runtime::Value)
      executor.instruction_count.should be > 0

      executor.reset_instruction_count
      executor.instruction_count.should eq(0)
    end
  end

  describe "gas exhaustion" do
    it "raises GasExhausted when limit is exceeded" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_instructions: 2_u64)
      executor = Awsm::Runtime::Executor.new(store, limits)

      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      # 5 instructions - should exceed limit of 2
      instructions = [
        Awsm::AST::I32ConstInstruction.new(1),
        Awsm::AST::I32ConstInstruction.new(2),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
        Awsm::AST::I32ConstInstruction.new(3),
        Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::I32Add),
      ] of Awsm::AST::Instruction

      code = Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, instructions)
      wasm_func = Awsm::Runtime::Store::WasmFunction.new(func_type, code)
      wasm_func.store = store
      func_idx = store.add_function(wasm_func)

      expect_raises(Awsm::Error::GasExhausted, /2/) do
        executor.call(func_idx, [] of Awsm::Runtime::Value)
      end
    end

    it "allows execution when under limit" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_instructions: 10_u64)
      executor = Awsm::Runtime::Executor.new(store, limits)

      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      instructions = [
        Awsm::AST::I32ConstInstruction.new(42),
      ] of Awsm::AST::Instruction

      code = Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, instructions)
      wasm_func = Awsm::Runtime::Store::WasmFunction.new(func_type, code)
      wasm_func.store = store
      func_idx = store.add_function(wasm_func)

      result = executor.call(func_idx, [] of Awsm::Runtime::Value)
      result[0].as_i32.should eq(42)
    end
  end

  describe "call depth limits" do
    it "raises CallStackLimitExceeded when call depth is exceeded" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_call_depth: 2_u32)
      executor = Awsm::Runtime::Executor.new(store, limits)

      # Create recursive function type
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      # Recursive call: call 0, return
      instructions = [
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
        Awsm::AST::CallInstruction.new(0_u32), # Recursive call
      ] of Awsm::AST::Instruction

      code = Awsm::AST::Function.new(0_u32, [Awsm::Types::ValueType::I32], instructions)
      wasm_func = Awsm::Runtime::Store::WasmFunction.new(func_type, code)
      wasm_func.store = store
      func_idx = store.add_function(wasm_func)

      expect_raises(Awsm::Error::CallStackLimitExceeded, /2/) do
        executor.call(func_idx, [Awsm::Runtime::Value.i32(5)])
      end
    end

    it "allows calls within depth limit" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(
        max_call_depth: 10_u32,
        max_instructions: 1000_u64
      )
      executor = Awsm::Runtime::Executor.new(store, limits)

      # Simple non-recursive function
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      instructions = [
        Awsm::AST::VarInstruction.new(Awsm::AST::Opcode::LocalGet, 0_u32),
      ] of Awsm::AST::Instruction

      code = Awsm::AST::Function.new(0_u32, [Awsm::Types::ValueType::I32], instructions)
      wasm_func = Awsm::Runtime::Store::WasmFunction.new(func_type, code)
      wasm_func.store = store
      func_idx = store.add_function(wasm_func)

      result = executor.call(func_idx, [Awsm::Runtime::Value.i32(42)])
      result[0].as_i32.should eq(42)
    end
  end

  describe "memory growth limits" do
    it "returns -1 when memory growth exceeds limit" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_memory_pages: 5_u32)
      executor = Awsm::Runtime::Executor.new(store, limits)

      # Create memory with 2 pages
      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(2_u32, nil))
      mem_idx = store.add_memory(memory)
      executor.memory_addrs = [mem_idx]

      # Try to grow by 4 pages (would be 6 total, exceeds limit of 5)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(4))

      instr = Awsm::AST::MemorySizeGrowInstruction.new(Awsm::AST::Opcode::MemoryGrow, mem_idx)
      executor.execute_memory_size_grow(instr)

      # Should return -1 (failure)
      result = executor.operand_stack.pop.as_i32
      result.should eq(-1)

      # Memory size should be unchanged
      memory.size.should eq(2)
    end

    it "allows growth within limit" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_memory_pages: 10_u32)
      executor = Awsm::Runtime::Executor.new(store, limits)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(2_u32, nil))
      mem_idx = store.add_memory(memory)
      executor.memory_addrs = [mem_idx]

      # Grow by 3 pages (total 5, within limit of 10)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(3))

      instr = Awsm::AST::MemorySizeGrowInstruction.new(Awsm::AST::Opcode::MemoryGrow, mem_idx)
      executor.execute_memory_size_grow(instr)

      # Should return old size (2)
      result = executor.operand_stack.pop.as_i32
      result.should eq(2)

      # Memory should be grown
      memory.size.should eq(5)
    end
  end

  describe "table growth limits" do
    it "returns -1 when table growth exceeds limit" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_table_elements: 8_u32)
      executor = Awsm::Runtime::Executor.new(store, limits)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(3_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Try to grow by 6 (would be 9 total, exceeds limit of 8)
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(6))

      instr = Awsm::AST::TableGrowInstruction.new(table_idx)
      executor.execute_table_grow_instr(instr)

      # Should return -1 (failure)
      result = executor.operand_stack.pop.as_i32
      result.should eq(-1)

      # Table size should be unchanged
      table.size.should eq(3)
    end

    it "allows growth within limit" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_table_elements: 20_u32)
      executor = Awsm::Runtime::Executor.new(store, limits)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(5_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Grow by 5 (total 10, within limit of 20)
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::TableGrowInstruction.new(table_idx)
      executor.execute_table_grow_instr(instr)

      # Should return old size (5)
      result = executor.operand_stack.pop.as_i32
      result.should eq(5)

      # Table should be grown
      table.size.should eq(10)
    end
  end
end
