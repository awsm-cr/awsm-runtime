require "../../spec_helper"

describe "Data Segment Initialization" do
  it "initializes active data segments in memory" do
    # Create a module with memory and a data segment
    mod = Awsm::AST::Module.new

    # Add a memory type (1 page = 64KB)
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # Add a data segment that writes "Hello" at offset 0
    hello_bytes = "Hello".to_slice
    offset_expr = [
      Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction),
    ]
    mod.data << Awsm::AST::Data.active(0_u32, offset_expr, hello_bytes)

    # Instantiate
    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Read the data from memory
    memory = store.memory(0_u32)
    result = Bytes.new(5)
    memory.read(0_u32, result)

    String.new(result).should eq("Hello")
  end

  it "initializes data segments at different offsets" do
    mod = Awsm::AST::Module.new
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # Add "Hello" at offset 0
    mod.data << Awsm::AST::Data.active(
      0_u32,
      [Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction)],
      "Hello".to_slice
    )

    # Add "World" at offset 100
    mod.data << Awsm::AST::Data.active(
      0_u32,
      [Awsm::AST::I32ConstInstruction.new(100).as(Awsm::AST::Instruction)],
      "World".to_slice
    )

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    memory = store.memory(0_u32)

    # Check "Hello" at offset 0
    result1 = Bytes.new(5)
    memory.read(0_u32, result1)
    String.new(result1).should eq("Hello")

    # Check "World" at offset 100
    result2 = Bytes.new(5)
    memory.read(100_u32, result2)
    String.new(result2).should eq("World")
  end

  it "skips passive data segments" do
    mod = Awsm::AST::Module.new
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # Add a passive data segment (should not be auto-initialized)
    mod.data << Awsm::AST::Data.passive("Passive".to_slice)

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Memory should be zero-initialized (passive data not copied)
    memory = store.memory(0_u32)
    result = Bytes.new(7)
    memory.read(0_u32, result)

    # Should be all zeros
    result.all? { |b| b == 0 }.should be_true
  end

  it "handles binary data correctly" do
    mod = Awsm::AST::Module.new
    mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(1_u32))

    # Add binary data (not just text)
    binary_data = Bytes[0x01, 0x02, 0x03, 0x04, 0xFF, 0xFE, 0xFD, 0xFC]
    mod.data << Awsm::AST::Data.active(
      0_u32,
      [Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction)],
      binary_data
    )

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    memory = store.memory(0_u32)
    result = Bytes.new(8)
    memory.read(0_u32, result)

    result.should eq(binary_data)
  end
end
