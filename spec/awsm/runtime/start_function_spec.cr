require "../../spec_helper"

describe "Start Function Support" do
  it "calls the start function on instantiation" do
    # We'll use a global to track if start was called
    # (since start functions can't return values)
    mod = Awsm::AST::Module.new

    # Add a memory to write to
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # Add a function type (no params, no results)
    func_type = Awsm::Types::FuncType.new(
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType)
    )
    mod.types << func_type

    # Add a function that writes a marker to memory
    # This proves the start function ran
    func = Awsm::AST::Function.new(
      0_u32,
      [] of Awsm::Types::ValueType,
      [
        # i32.const 0 (address)
        Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction),
        # i32.const 42 (value to store)
        Awsm::AST::I32ConstInstruction.new(42).as(Awsm::AST::Instruction),
        # i32.store
        Awsm::AST::MemoryInstruction.new(
          Awsm::AST::Opcode::I32Store,
          Awsm::AST::MemArg.new(2_u32, 0_u32)
        ).as(Awsm::AST::Instruction),
      ]
    )
    mod.function_types << 0_u32
    mod.functions << func

    # Set function 0 as the start function
    mod.start = 0_u32

    # Instantiate (this should run the start function)
    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Check that the start function wrote 42 to memory
    memory = store.memory(0_u32)
    value = memory.read_i32(0_u32)

    value.should eq(42)
  end

  it "works without a start function" do
    # Module with no start function should instantiate normally
    mod = Awsm::AST::Module.new
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # No start function set (mod.start is nil)

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Memory should be zero-initialized
    memory = store.memory(0_u32)
    value = memory.read_i32(0_u32)

    value.should eq(0)
  end

  it "start function can call other functions" do
    mod = Awsm::AST::Module.new
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # Function type: () -> ()
    func_type = Awsm::Types::FuncType.new(
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType)
    )
    mod.types << func_type

    # Function 0: writes 100 to memory[0]
    func0 = Awsm::AST::Function.new(
      0_u32,
      [] of Awsm::Types::ValueType,
      [
        Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction),
        Awsm::AST::I32ConstInstruction.new(100).as(Awsm::AST::Instruction),
        Awsm::AST::MemoryInstruction.new(
          Awsm::AST::Opcode::I32Store,
          Awsm::AST::MemArg.new(2_u32, 0_u32)
        ).as(Awsm::AST::Instruction),
      ]
    )

    # Function 1 (start): calls function 0
    func1 = Awsm::AST::Function.new(
      0_u32,
      [] of Awsm::Types::ValueType,
      [
        Awsm::AST::CallInstruction.new(0_u32).as(Awsm::AST::Instruction),
      ]
    )

    mod.function_types << 0_u32
    mod.function_types << 0_u32
    mod.functions << func0
    mod.functions << func1

    # Set function 1 as the start function
    mod.start = 1_u32

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Check that function 0 was called (via function 1)
    memory = store.memory(0_u32)
    value = memory.read_i32(0_u32)

    value.should eq(100)
  end
end
