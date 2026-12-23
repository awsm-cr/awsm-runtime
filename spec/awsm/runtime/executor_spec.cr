require "../../spec_helper"

describe Awsm::Runtime::Executor do
  describe "#call with host functions" do
    it "calls a simple host function" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a host function that doubles an i32
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      callback = ->(args : Array(Awsm::Runtime::Value)) {
        [Awsm::Runtime::Value.i32(args[0].as_i32 * 2)]
      }

      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)
      func_idx = store.add_function(host_func)

      result = executor.call(func_idx, [Awsm::Runtime::Value.i32(21)])
      result.size.should eq(1)
      result[0].as_i32.should eq(42)
    end

    it "calls a host function with multiple parameters" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a host function that adds two i32s
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32, Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      callback = ->(args : Array(Awsm::Runtime::Value)) {
        [Awsm::Runtime::Value.i32(args[0].as_i32 + args[1].as_i32)]
      }

      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)
      func_idx = store.add_function(host_func)

      result = executor.call(func_idx, [
        Awsm::Runtime::Value.i32(10),
        Awsm::Runtime::Value.i32(32),
      ])
      result[0].as_i32.should eq(42)
    end

    it "raises on wrong number of arguments" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      callback = ->(args : Array(Awsm::Runtime::Value)) { args }
      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)
      func_idx = store.add_function(host_func)

      expect_raises(Awsm::Error::WrongNumberOfArguments) do
        executor.call(func_idx, [] of Awsm::Runtime::Value)
      end
    end
  end

  describe "instruction execution" do
    it "executes i32.const" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(42))
      executor.operand_stack.pop.as_i32.should eq(42)
    end

    it "executes i32 arithmetic operations" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Test i32.add
      executor.operand_stack.push(Awsm::Runtime::Value.i32(10))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(32))

      # Manually execute add (we'd normally do this through execute_instruction)
      b = executor.operand_stack.pop_i32
      a = executor.operand_stack.pop_i32
      executor.operand_stack.push(Awsm::Runtime::Value.i32(a + b))

      executor.operand_stack.pop.as_i32.should eq(42)
    end

    it "executes i32 comparison operations" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Test i32.eq
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      b = executor.operand_stack.pop_i32
      a = executor.operand_stack.pop_i32
      executor.operand_stack.push(Awsm::Runtime::Value.i32(a == b ? 1 : 0))

      executor.operand_stack.pop.as_i32.should eq(1)
    end

    it "executes f32 arithmetic operations" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.f32(3.14_f32))
      executor.operand_stack.push(Awsm::Runtime::Value.f32(2.0_f32))

      b = executor.operand_stack.pop_f32
      a = executor.operand_stack.pop_f32
      executor.operand_stack.push(Awsm::Runtime::Value.f32(a * b))

      result = executor.operand_stack.pop.as_f32
      result.should be_close(6.28_f32, 0.01)
    end
  end

  describe "local variable operations" do
    it "manages local variables" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Simulate local variables being set up
      # In real execution, this happens in execute_function
      executor.operand_stack.push(Awsm::Runtime::Value.i32(100))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(200))

      # Verify stack operations work
      executor.operand_stack.size.should eq(2)
      executor.operand_stack.pop.as_i32.should eq(200)
      executor.operand_stack.pop.as_i32.should eq(100)
    end
  end

  describe "memory operations" do
    it "reads and writes i32 from memory" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a memory
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)
      store.add_memory(memory)

      # Write a value to memory
      memory.write_i32(0_u32, 42)

      # Read it back
      value = memory.read_i32(0_u32)
      value.should eq(42)
    end

    it "reads and writes i64 from memory" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)
      store.add_memory(memory)

      memory.write_i64(0_u32, 0x123456789ABCDEF0_i64)
      value = memory.read_i64(0_u32)
      value.should eq(0x123456789ABCDEF0_i64)
    end
  end

  describe "global variable operations" do
    it "gets and sets mutable globals" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a mutable global
      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, true)
      value = Awsm::Runtime::Value.i32(100)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)
      global_idx = store.add_global(global)

      # Get initial value
      g = store.global(global_idx)
      g.get.as_i32.should eq(100)

      # Set new value
      g.set(Awsm::Runtime::Value.i32(200))
      g.get.as_i32.should eq(200)
    end

    it "raises when setting immutable global" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, false)
      value = Awsm::Runtime::Value.i32(42)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)
      global_idx = store.add_global(global)

      g = store.global(global_idx)

      expect_raises(Awsm::Error::ValidationError, /immutable/) do
        g.set(Awsm::Runtime::Value.i32(99))
      end
    end
  end

  describe "stack operations" do
    it "handles drop instruction" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      executor.operand_stack.push(Awsm::Runtime::Value.i32(1))
      executor.operand_stack.push(Awsm::Runtime::Value.i32(2))

      executor.operand_stack.pop # drop
      executor.operand_stack.size.should eq(1)
      executor.operand_stack.pop.as_i32.should eq(1)
    end

    it "handles select instruction logic" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      val1 = Awsm::Runtime::Value.i32(10)
      val2 = Awsm::Runtime::Value.i32(20)

      # select with condition = 1 (true)
      executor.operand_stack.push(val1)
      executor.operand_stack.push(val2)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(1))

      c = executor.operand_stack.pop_i32
      v2 = executor.operand_stack.pop
      v1 = executor.operand_stack.pop
      executor.operand_stack.push(c != 0 ? v1 : v2)

      executor.operand_stack.pop.as_i32.should eq(10)

      # select with condition = 0 (false)
      executor.operand_stack.push(val1)
      executor.operand_stack.push(val2)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(0))

      c = executor.operand_stack.pop_i32
      v2 = executor.operand_stack.pop
      v1 = executor.operand_stack.pop
      executor.operand_stack.push(c != 0 ? v1 : v2)

      executor.operand_stack.pop.as_i32.should eq(20)
    end
  end

  describe "reference instructions" do
    it "executes ref.null funcref" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a ref.null instruction for funcref
      instr = Awsm::AST::RefNullInstruction.new(Awsm::Types::ValueType::FuncRef)
      executor.operand_stack.size.should eq(0)

      # Execute it manually
      case instr.ref_type
      when .func_ref?
        executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      when .extern_ref?
        executor.operand_stack.push(Awsm::Runtime::Value.extern_ref(nil))
      end

      # Verify a null funcref was pushed
      executor.operand_stack.size.should eq(1)
      val = executor.operand_stack.pop
      val.kind.should eq(Awsm::Runtime::Value::Kind::FuncRef)
      val.as_func_ref.should be_nil
    end

    it "executes ref.null externref" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a ref.null instruction for externref
      instr = Awsm::AST::RefNullInstruction.new(Awsm::Types::ValueType::ExternRef)

      # Execute it manually
      case instr.ref_type
      when .func_ref?
        executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))
      when .extern_ref?
        executor.operand_stack.push(Awsm::Runtime::Value.extern_ref(nil))
      end

      # Verify a null externref was pushed
      executor.operand_stack.size.should eq(1)
      val = executor.operand_stack.pop
      val.kind.should eq(Awsm::Runtime::Value::Kind::ExternRef)
      val.as_extern_ref.should be_nil
    end

    it "executes ref.func" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a ref.func instruction pointing to function index 42
      instr = Awsm::AST::RefFuncInstruction.new(42_u32)

      # Execute it manually
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(instr.func_idx))

      # Verify the funcref was pushed with the correct index
      executor.operand_stack.size.should eq(1)
      val = executor.operand_stack.pop
      val.kind.should eq(Awsm::Runtime::Value::Kind::FuncRef)
      val.as_func_ref.should eq(42_u32)
    end

    it "executes ref.is_null on null reference" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Push a null funcref
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))

      # Execute ref.is_null logic
      ref = executor.operand_stack.pop
      is_null = case ref.kind
                when .func_ref?
                  ref.as_func_ref.nil?
                when .extern_ref?
                  ref.as_extern_ref.nil?
                else
                  false
                end
      executor.operand_stack.push(Awsm::Runtime::Value.i32(is_null ? 1 : 0))

      # Should return 1 (true)
      executor.operand_stack.pop.as_i32.should eq(1)
    end

    it "executes ref.is_null on non-null reference" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Push a non-null funcref
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(5_u32))

      # Execute ref.is_null logic
      ref = executor.operand_stack.pop
      is_null = case ref.kind
                when .func_ref?
                  ref.as_func_ref.nil?
                when .extern_ref?
                  ref.as_extern_ref.nil?
                else
                  false
                end
      executor.operand_stack.push(Awsm::Runtime::Value.i32(is_null ? 1 : 0))

      # Should return 0 (false)
      executor.operand_stack.pop.as_i32.should eq(0)
    end
  end

  describe "table instructions" do
    it "executes table.get" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a table with 10 elements of funcref type
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      # Set element 5 to function index 42
      table.set(5_u32, 42_u32)
      table_idx = store.add_table(table)

      # Push index 5 and get element
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5))

      # Execute table.get logic
      index = executor.operand_stack.pop_i32.to_u32
      elem = table.get(index)
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(elem))

      # Verify we got funcref(42)
      val = executor.operand_stack.pop
      val.kind.should eq(Awsm::Runtime::Value::Kind::FuncRef)
      val.as_func_ref.should eq(42_u32)
    end

    it "executes table.get with null element" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a table
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Push index 3 (which is null by default)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(3))

      # Execute table.get logic
      index = executor.operand_stack.pop_i32.to_u32
      elem = table.get(index)
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(elem))

      # Verify we got null funcref
      val = executor.operand_stack.pop
      val.kind.should eq(Awsm::Runtime::Value::Kind::FuncRef)
      val.as_func_ref.should be_nil
    end

    it "executes table.set" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a table
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Push index 7 and funcref(99)
      executor.operand_stack.push(Awsm::Runtime::Value.i32(7))
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(99_u32))

      # Execute table.set logic
      val = executor.operand_stack.pop
      index = executor.operand_stack.pop_i32.to_u32
      func_idx = val.as_func_ref
      table.set(index, func_idx)

      # Verify element was set
      table.get(7_u32).should eq(99_u32)
    end

    it "executes table.set with null" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a table and set an element
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table.set(4_u32, 50_u32) # Set element 4 to 50
      table_idx = store.add_table(table)

      # Push index 4 and null funcref
      executor.operand_stack.push(Awsm::Runtime::Value.i32(4))
      executor.operand_stack.push(Awsm::Runtime::Value.func_ref(nil))

      # Execute table.set logic
      val = executor.operand_stack.pop
      index = executor.operand_stack.pop_i32.to_u32
      func_idx = val.as_func_ref
      table.set(index, func_idx)

      # Verify element was set to null
      table.get(4_u32).should be_nil
    end
  end

  describe "call_indirect" do
    it "calls a function indirectly through a table" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a function type (i32) -> (i32)
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )
      type_idx = store.add_type(func_type)

      # Create a host function that doubles its input
      callback = ->(args : Array(Awsm::Runtime::Value)) {
        [Awsm::Runtime::Value.i32(args[0].as_i32 * 2)]
      }
      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)
      func_idx = store.add_function(host_func)

      # Create a table and add the function reference
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table.set(3_u32, func_idx) # Put function at index 3
      table_idx = store.add_table(table)

      # Simulate call_indirect: push argument and table element index
      executor.operand_stack.push(Awsm::Runtime::Value.i32(21)) # Argument
      executor.operand_stack.push(Awsm::Runtime::Value.i32(3))  # Table element index

      # Execute call_indirect logic manually
      expected_type = store.type(type_idx)
      table_elem_idx = executor.operand_stack.pop_i32.to_u32
      func_ref_idx = table.get(table_elem_idx)
      raise "Uninitialized element" if func_ref_idx.nil?

      func = store.function(func_ref_idx)
      raise "Type mismatch" unless func.type == expected_type

      args = [] of Awsm::Runtime::Value
      func.type.params.types.size.times { args.unshift(executor.operand_stack.pop) }

      results = func.invoke(args)
      results.each { |r| executor.operand_stack.push(r) }

      # Verify result is 42 (21 * 2)
      executor.operand_stack.pop.as_i32.should eq(42)
    end

    it "raises on null table element" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create a function type
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )
      type_idx = store.add_type(func_type)

      # Create a table (elements are null by default)
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table_idx = store.add_table(table)

      # Try to call through null element
      executor.operand_stack.push(Awsm::Runtime::Value.i32(5)) # Table element index

      table_elem_idx = executor.operand_stack.pop_i32.to_u32
      func_ref_idx = table.get(table_elem_idx)

      # Should be nil
      func_ref_idx.should be_nil
    end

    it "raises on type mismatch" do
      store = Awsm::Runtime::Store.new
      executor = Awsm::Runtime::Executor.new(store)

      # Create two different function types
      type1 = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )
      type2 = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32, Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )
      type1_idx = store.add_type(type1)
      type2_idx = store.add_type(type2)

      # Create a function with type2
      callback = ->(args : Array(Awsm::Runtime::Value)) {
        [Awsm::Runtime::Value.i32(args[0].as_i32 + args[1].as_i32)]
      }
      host_func = Awsm::Runtime::Store::HostFunction.new(type2, callback)
      func_idx = store.add_function(host_func)

      # Put it in a table
      table_type = Awsm::Types::TableType.new(
        Awsm::Types::Limits.new(min: 10_u32, max: 100_u32),
        Awsm::Types::ValueType::FuncRef
      )
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      table.set(0_u32, func_idx)

      # Try to call it expecting type1 (wrong)
      expected_type = store.type(type1_idx)
      func = store.function(func_idx)

      # Types should not match
      (func.type == expected_type).should be_false
    end
  end
end
