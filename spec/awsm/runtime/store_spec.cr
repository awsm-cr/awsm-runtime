require "../../spec_helper"

describe Awsm::Runtime::Store do
  describe "#add_function and #function" do
    it "stores and retrieves host functions" do
      store = Awsm::Runtime::Store.new
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      callback = ->(args : Array(Awsm::Runtime::Value)) {
        [Awsm::Runtime::Value.i32(args[0].as_i32 * 2)]
      }

      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)
      idx = store.add_function(host_func)

      idx.should eq(0)
      retrieved = store.function(0_u32)
      retrieved.type.should eq(func_type)
    end

    it "invokes host functions" do
      store = Awsm::Runtime::Store.new
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
      )

      callback = ->(args : Array(Awsm::Runtime::Value)) {
        [Awsm::Runtime::Value.i32(args[0].as_i32 + 10)]
      }

      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)
      store.add_function(host_func)

      func = store.function(0_u32)
      result = func.invoke([Awsm::Runtime::Value.i32(5)])
      result.size.should eq(1)
      result[0].as_i32.should eq(15)
    end

    it "raises on invalid function index" do
      store = Awsm::Runtime::Store.new

      expect_raises(Awsm::Error::InvalidFunctionIndex) do
        store.function(0_u32)
      end
    end

    it "tracks function count" do
      store = Awsm::Runtime::Store.new
      store.function_count.should eq(0)

      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.empty,
        Awsm::Types::ResultType.empty
      )
      callback = ->(args : Array(Awsm::Runtime::Value)) { [] of Awsm::Runtime::Value }
      host_func = Awsm::Runtime::Store::HostFunction.new(func_type, callback)

      store.add_function(host_func)
      store.function_count.should eq(1)

      store.add_function(host_func)
      store.function_count.should eq(2)
    end
  end

  describe "#add_memory and #memory" do
    it "stores and retrieves memories" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Types::Limits.new(min: 1_u32, max: 10_u32)
      memory = Awsm::Runtime::Memory.new(limits)

      idx = store.add_memory(memory)
      idx.should eq(0)

      retrieved = store.memory(0_u32)
      retrieved.size.should eq(1)
    end

    it "raises on invalid memory index" do
      store = Awsm::Runtime::Store.new

      expect_raises(Awsm::Error::InvalidMemoryIndex) do
        store.memory(0_u32)
      end
    end

    it "tracks memory count" do
      store = Awsm::Runtime::Store.new
      store.memory_count.should eq(0)

      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)
      store.add_memory(memory)

      store.memory_count.should eq(1)
    end
  end

  describe "#add_table and #table" do
    it "stores and retrieves tables" do
      store = Awsm::Runtime::Store.new
      limits = Awsm::Types::Limits.new(min: 5_u32, max: 10_u32)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      idx = store.add_table(table)
      idx.should eq(0)

      retrieved = store.table(0_u32)
      retrieved.size.should eq(5)
    end

    it "raises on invalid table index" do
      store = Awsm::Runtime::Store.new

      expect_raises(Awsm::Error::InvalidTableIndex) do
        store.table(0_u32)
      end
    end

    it "tracks table count" do
      store = Awsm::Runtime::Store.new
      store.table_count.should eq(0)

      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)
      store.add_table(table)

      store.table_count.should eq(1)
    end
  end

  describe "#add_global and #global" do
    it "stores and retrieves globals" do
      store = Awsm::Runtime::Store.new
      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, true)
      value = Awsm::Runtime::Value.i32(42)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)

      idx = store.add_global(global)
      idx.should eq(0)

      retrieved = store.global(0_u32)
      retrieved.get.as_i32.should eq(42)
    end

    it "raises on invalid global index" do
      store = Awsm::Runtime::Store.new

      expect_raises(Awsm::Error::InvalidGlobalIndex) do
        store.global(0_u32)
      end
    end

    it "tracks global count" do
      store = Awsm::Runtime::Store.new
      store.global_count.should eq(0)

      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, false)
      value = Awsm::Runtime::Value.i32(0)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)
      store.add_global(global)

      store.global_count.should eq(1)
    end
  end

  describe "TableInstance" do
    it "initializes with correct size" do
      limits = Awsm::Types::Limits.new(min: 3_u32, max: 10_u32)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      table.size.should eq(3)
    end

    it "gets and sets elements" do
      limits = Awsm::Types::Limits.new(min: 5_u32, max: nil)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      table.get(0_u32).should be_nil
      table.set(0_u32, 42_u32)
      table.get(0_u32).should eq(42)
    end

    it "raises on out of bounds access" do
      limits = Awsm::Types::Limits.new(min: 3_u32, max: nil)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      expect_raises(Awsm::Error::TableAccessOutOfBounds) do
        table.get(5_u32)
      end

      expect_raises(Awsm::Error::TableAccessOutOfBounds) do
        table.set(5_u32, 1_u32)
      end
    end

    it "grows the table" do
      limits = Awsm::Types::Limits.new(min: 2_u32, max: 10_u32)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      table.size.should eq(2)
      old_size = table.grow(3_u32, nil)

      old_size.should eq(2)
      table.size.should eq(5)
    end

    it "returns -1 when growth exceeds max" do
      limits = Awsm::Types::Limits.new(min: 2_u32, max: 5_u32)
      table_type = Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef)
      table = Awsm::Runtime::Store::TableInstance.new(table_type)

      result = table.grow(4_u32, nil) # Would exceed max of 5
      result.should eq(-1)
      table.size.should eq(2) # Unchanged
    end
  end

  describe "GlobalInstance" do
    it "gets mutable global value" do
      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, true)
      value = Awsm::Runtime::Value.i32(100)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)

      global.get.as_i32.should eq(100)
    end

    it "sets mutable global value" do
      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I64, true)
      value = Awsm::Runtime::Value.i64(50_i64)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)

      new_value = Awsm::Runtime::Value.i64(99_i64)
      global.set(new_value)
      global.get.as_i64.should eq(99)
    end

    it "raises when setting immutable global" do
      global_type = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, false)
      value = Awsm::Runtime::Value.i32(42)
      global = Awsm::Runtime::Store::GlobalInstance.new(global_type, value)

      expect_raises(Awsm::Error::ValidationError, /immutable/) do
        global.set(Awsm::Runtime::Value.i32(10))
      end
    end
  end
end
