require "../../spec_helper"

describe "Bulk Memory Operations" do
  describe "memory.init" do
    it "initializes memory from data segment" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create memory
      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      # Create data segment
      data = Bytes[1, 2, 3, 4, 5]
      data_idx = store.add_data_segment(data)

      # Push arguments: d (dest), s (source), n (count)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(10)) # d
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))  # s
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))  # n

      # Execute memory.init
      instr = Awsm::AST::MemoryInitInstruction.new(data_idx, mem_idx)
      executor.execute_memory_init(instr)

      # Verify data was copied
      memory.read_byte(10_u32).should eq(1)
      memory.read_byte(11_u32).should eq(2)
      memory.read_byte(12_u32).should eq(3)
      memory.read_byte(13_u32).should eq(4)
      memory.read_byte(14_u32).should eq(5)
    end

    it "raises on out of bounds access" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      data = Bytes[1, 2, 3, 4, 5]
      data_idx = store.add_data_segment(data)

      # Try to copy beyond memory bounds
      executor.operand_stack.push(Awsm::Runtime::Value.i32(65535)) # d (near end)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))     # s
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))     # n

      instr = Awsm::AST::MemoryInitInstruction.new(data_idx, mem_idx)
      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        executor.execute_memory_init(instr)
      end
    end

    it "raises when data segment is dropped" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      data = Bytes[1, 2, 3, 4, 5]
      data_idx = store.add_data_segment(data)

      # Drop the segment
      store.drop_data_segment(data_idx)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::MemoryInitInstruction.new(data_idx, mem_idx)
      expect_raises(Exception, /dropped/) do
        executor.execute_memory_init(instr)
      end
    end
  end

  describe "data.drop" do
    it "drops a data segment" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      data = Bytes[1, 2, 3, 4, 5]
      data_idx = store.add_data_segment(data)

      store.data_segment(data_idx).should_not be_nil

      instr = Awsm::AST::DataDropInstruction.new(data_idx)
      executor.execute_data_drop(instr)

      store.data_segment(data_idx).should be_nil
    end
  end

  describe "memory.copy" do
    it "copies memory regions forward" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      # Write initial data
      5.times do |i|
        memory.write_byte(i.to_u32, (i + 1).to_u8)
      end

      # Copy: d=10, s=0, n=5
      executor.operand_stack.push(Awsm::Runtime::Value.i32(10)) # d
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))  # s
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))  # n

      instr = Awsm::AST::MemoryCopyInstruction.new(mem_idx, mem_idx)
      executor.execute_memory_copy(instr)

      # Verify copy
      memory.read_byte(10_u32).should eq(1)
      memory.read_byte(11_u32).should eq(2)
      memory.read_byte(12_u32).should eq(3)
      memory.read_byte(13_u32).should eq(4)
      memory.read_byte(14_u32).should eq(5)
    end

    it "handles overlapping regions correctly (backward copy)" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      # Write initial data at positions 0-4
      5.times do |i|
        memory.write_byte(i.to_u32, (i + 1).to_u8)
      end

      # Copy with overlap: d=2, s=0, n=5 (dest > src, so copy backward)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(2)) # d
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0)) # s
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5)) # n

      instr = Awsm::AST::MemoryCopyInstruction.new(mem_idx, mem_idx)
      executor.execute_memory_copy(instr)

      # Verify overlapping copy worked correctly
      memory.read_byte(2_u32).should eq(1)
      memory.read_byte(3_u32).should eq(2)
      memory.read_byte(4_u32).should eq(3)
      memory.read_byte(5_u32).should eq(4)
      memory.read_byte(6_u32).should eq(5)
    end

    it "raises on out of bounds" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(65535))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::MemoryCopyInstruction.new(mem_idx, mem_idx)
      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        executor.execute_memory_copy(instr)
      end
    end
  end

  describe "memory.fill" do
    it "fills memory with a value" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      # Fill: d=10, val=42, n=5
      executor.operand_stack.push(Awsm::Runtime::Value.i32(10)) # d
      executor.operand_stack.push(Awsm::Runtime::Value.i32(42)) # val
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))  # n

      instr = Awsm::AST::MemoryFillInstruction.new(mem_idx)
      executor.execute_memory_fill(instr)

      # Verify fill
      5.times do |i|
        memory.read_byte((10 + i).to_u32).should eq(42)
      end
    end

    it "raises on out of bounds" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32, nil))
      mem_idx = store.add_memory(memory)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(65535))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::MemoryFillInstruction.new(mem_idx)
      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        executor.execute_memory_fill(instr)
      end
    end
  end

  describe "table.init" do
    it "initializes table from element segment" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create table
      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(10_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Create element segment
      elem = [1_u32, 2_u32, 3_u32, 4_u32, 5_u32] of UInt32?
      elem_idx = store.add_elem_segment(elem)

      # table.init: d=2, s=0, n=5
      executor.operand_stack.push(Awsm::Runtime::Value.i32(2)) # d
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0)) # s
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5)) # n

      instr = Awsm::AST::TableInitInstruction.new(elem_idx, table_idx)
      executor.execute_table_init(instr)

      # Verify
      table.get(2_u32).should eq(1_u32)
      table.get(3_u32).should eq(2_u32)
      table.get(4_u32).should eq(3_u32)
      table.get(5_u32).should eq(4_u32)
      table.get(6_u32).should eq(5_u32)
    end

    it "raises when element segment is dropped" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(10_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      elem = [1_u32, 2_u32, 3_u32] of UInt32?
      elem_idx = store.add_elem_segment(elem)

      # Drop segment
      store.drop_elem_segment(elem_idx)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(3))

      instr = Awsm::AST::TableInitInstruction.new(elem_idx, table_idx)
      expect_raises(Exception, /dropped/) do
        executor.execute_table_init(instr)
      end
    end
  end

  describe "elem.drop" do
    it "drops an element segment" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      elem = [1_u32, 2_u32, 3_u32] of UInt32?
      elem_idx = store.add_elem_segment(elem)

      store.elem_segment(elem_idx).should_not be_nil

      instr = Awsm::AST::ElemDropInstruction.new(elem_idx)
      executor.execute_elem_drop(instr)

      store.elem_segment(elem_idx).should be_nil
    end
  end

  describe "table.copy" do
    it "copies table elements" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(20_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Set initial values
      5.times do |i|
        table.set(i.to_u32, (i + 1).to_u32)
      end

      # table.copy: d=10, s=0, n=5
      executor.operand_stack.push(Awsm::Runtime::Value.i32(10))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::TableCopyInstruction.new(table_idx, table_idx)
      executor.execute_table_copy(instr)

      # Verify
      table.get(10_u32).should eq(1_u32)
      table.get(11_u32).should eq(2_u32)
      table.get(12_u32).should eq(3_u32)
      table.get(13_u32).should eq(4_u32)
      table.get(14_u32).should eq(5_u32)
    end

    it "handles overlapping regions" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(20_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      5.times do |i|
        table.set(i.to_u32, (i + 1).to_u32)
      end

      # Overlapping copy: d=2, s=0, n=5
      executor.operand_stack.push(Awsm::Runtime::Value.i32(2))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::TableCopyInstruction.new(table_idx, table_idx)
      executor.execute_table_copy(instr)

      # Verify backward copy worked
      table.get(2_u32).should eq(1_u32)
      table.get(3_u32).should eq(2_u32)
      table.get(4_u32).should eq(3_u32)
      table.get(5_u32).should eq(4_u32)
      table.get(6_u32).should eq(5_u32)
    end
  end

  describe "table.grow" do
    it "grows a table" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(5_u32, 20_u32), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      table.size.should eq(5)

      # table.grow: val=null, delta=5
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      instr = Awsm::AST::TableGrowInstruction.new(table_idx)
      executor.execute_table_grow_instr(instr)

      # Should return old size (5)
      executor.operand_stack.pop.as_i32.should eq(5)
      table.size.should eq(10)
    end

    it "returns -1 when exceeding limits" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Runtime::ExecutionLimits.new(max_table_elements: 10_u32)
      executor = Awsm::Runtime::Executor.new(store, limits)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(5_u32, 100_u32), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(10)) # Would exceed limit

      instr = Awsm::AST::TableGrowInstruction.new(table_idx)
      executor.execute_table_grow_instr(instr)

      # Should return -1 (failure)
      executor.operand_stack.pop.as_i32.should eq(-1)
      table.size.should eq(5) # Unchanged
    end
  end

  describe "table.size" do
    it "returns table size" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(42_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      instr = Awsm::AST::TableSizeInstruction.new(table_idx)
      executor.execute_table_size_instr(instr)

      executor.operand_stack.pop.as_i32.should eq(42)
    end
  end

  describe "table.fill" do
    it "fills table with a value" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(20_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # table.fill: i=5, val=99, n=3
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))       # i
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(99)) # val
      executor.operand_stack.push(Awsm::Runtime::Value.i32(3))       # n

      instr = Awsm::AST::TableFillInstruction.new(table_idx)
      executor.execute_table_fill_instr(instr)

      # Verify
      table.get(5_u32).should eq(99_u32)
      table.get(6_u32).should eq(99_u32)
      table.get(7_u32).should eq(99_u32)
    end

    it "raises on out of bounds" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      table_type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(10_u32, nil), Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(9))
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5)) # Would go past end

      instr = Awsm::AST::TableFillInstruction.new(table_idx)
      expect_raises(Exception, /bounds/) do
        executor.execute_table_fill_instr(instr)
      end
    end
  end
end

describe "Saturating Truncate Operations" do
  describe "i32.trunc_sat_f32_s" do
    it "converts float to int with saturation" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.f32(42.7_f32))

      instr = Awsm::AST::FcInstruction.new(Awsm::AST::FcOpcode::I32TruncSatF32S)
      executor.execute_fc(instr)

      executor.operand_stack.pop.as_i32.should eq(42)
    end

    it "saturates to 0 on NaN" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.f32(Float32::NAN))

      instr = Awsm::AST::FcInstruction.new(Awsm::AST::FcOpcode::I32TruncSatF32S)
      executor.execute_fc(instr)

      executor.operand_stack.pop.as_i32.should eq(0)
    end

    it "saturates to max on overflow" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.f32(1e10_f32))

      instr = Awsm::AST::FcInstruction.new(Awsm::AST::FcOpcode::I32TruncSatF32S)
      executor.execute_fc(instr)

      executor.operand_stack.pop.as_i32.should eq(Int32::MAX)
    end

    it "saturates to min on underflow" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.f32(-1e10_f32))

      instr = Awsm::AST::FcInstruction.new(Awsm::AST::FcOpcode::I32TruncSatF32S)
      executor.execute_fc(instr)

      executor.operand_stack.pop.as_i32.should eq(Int32::MIN)
    end
  end

  describe "i32.trunc_sat_f32_u" do
    it "saturates to 0 on negative" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.f32(-5.0_f32))

      instr = Awsm::AST::FcInstruction.new(Awsm::AST::FcOpcode::I32TruncSatF32U)
      executor.execute_fc(instr)

      executor.operand_stack.pop.as_i32.should eq(0)
    end
  end
end
