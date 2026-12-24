require "../../spec_helper"

describe "Element Segment Initialization" do
  it "initializes active element segments in tables" do
    # Create a module with a table and element segment
    mod = Awsm::AST::Module.new

    # Add a function type
    func_type = Awsm::Types::FuncType.new(
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType)
    )
    mod.types << func_type

    # Add a function
    func = Awsm::AST::Function.new(
      0_u32,
      [] of Awsm::Types::ValueType,
      [Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::Nop).as(Awsm::AST::Instruction)]
    )
    mod.functions << func

    # Add a table (10 entries)
    table_type = Awsm::Types::TableType.new(
      Awsm::Types::Limits.new(10_u32),
      Awsm::Types::ValueType::FuncRef
    )
    mod.tables << Awsm::AST::Table.new(table_type)

    # Add an element segment that stores function 0 at table index 0
    offset_expr = [Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction)]
    init_exprs = [
      [Awsm::AST::RefFuncInstruction.new(0_u32).as(Awsm::AST::Instruction)],
    ]
    mod.elements << Awsm::AST::Element.active(0_u32, offset_expr, Awsm::Types::ValueType::FuncRef, init_exprs)

    # Instantiate
    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Check that function 0 is in the table at index 0
    table = store.table(0_u32)
    func_idx = table.get(0_u32)

    func_idx.should_not be_nil
    func_idx.should eq(0_u32)
  end

  it "initializes elements at different offsets" do
    mod = Awsm::AST::Module.new

    # Add function types and functions
    func_type = Awsm::Types::FuncType.new(
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType)
    )
    mod.types << func_type

    # Add 3 functions
    3.times do |i|
      func = Awsm::AST::Function.new(
        0_u32,
        [] of Awsm::Types::ValueType,
        [Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::Nop).as(Awsm::AST::Instruction)]
      )
      mod.functions << func
    end

    # Add a table
    table_type = Awsm::Types::TableType.new(
      Awsm::Types::Limits.new(10_u32),
      Awsm::Types::ValueType::FuncRef
    )
    mod.tables << Awsm::AST::Table.new(table_type)

    # Element at offset 0: function 0
    mod.elements << Awsm::AST::Element.active(
      0_u32,
      [Awsm::AST::I32ConstInstruction.new(0).as(Awsm::AST::Instruction)],
      Awsm::Types::ValueType::FuncRef,
      [[Awsm::AST::RefFuncInstruction.new(0_u32).as(Awsm::AST::Instruction)]]
    )

    # Element at offset 5: functions 1 and 2
    mod.elements << Awsm::AST::Element.active(
      0_u32,
      [Awsm::AST::I32ConstInstruction.new(5).as(Awsm::AST::Instruction)],
      Awsm::Types::ValueType::FuncRef,
      [
        [Awsm::AST::RefFuncInstruction.new(1_u32).as(Awsm::AST::Instruction)],
        [Awsm::AST::RefFuncInstruction.new(2_u32).as(Awsm::AST::Instruction)],
      ]
    )

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    table = store.table(0_u32)

    # Check function 0 at index 0
    table.get(0_u32).should eq(0_u32)

    # Check functions 1 and 2 at indices 5 and 6
    table.get(5_u32).should eq(1_u32)
    table.get(6_u32).should eq(2_u32)

    # Indices 1-4 should be null
    table.get(1_u32).should be_nil
    table.get(2_u32).should be_nil
    table.get(3_u32).should be_nil
    table.get(4_u32).should be_nil
  end

  it "skips passive element segments" do
    mod = Awsm::AST::Module.new

    # Add a function
    func_type = Awsm::Types::FuncType.new(
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType)
    )
    mod.types << func_type
    mod.functions << Awsm::AST::Function.new(
      0_u32,
      [] of Awsm::Types::ValueType,
      [Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::Nop).as(Awsm::AST::Instruction)]
    )

    # Add a table
    table_type = Awsm::Types::TableType.new(
      Awsm::Types::Limits.new(10_u32),
      Awsm::Types::ValueType::FuncRef
    )
    mod.tables << Awsm::AST::Table.new(table_type)

    # Add a passive element segment (should not be auto-initialized)
    mod.elements << Awsm::AST::Element.passive(
      Awsm::Types::ValueType::FuncRef,
      [[Awsm::AST::RefFuncInstruction.new(0_u32).as(Awsm::AST::Instruction)]]
    )

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Table should remain empty (passive element not copied)
    table = store.table(0_u32)
    table.get(0_u32).should be_nil
  end

  it "skips declarative element segments" do
    mod = Awsm::AST::Module.new

    # Add a function
    func_type = Awsm::Types::FuncType.new(
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType),
      Awsm::Types::ResultType.new([] of Awsm::Types::ValueType)
    )
    mod.types << func_type
    mod.functions << Awsm::AST::Function.new(
      0_u32,
      [] of Awsm::Types::ValueType,
      [Awsm::AST::SimpleInstruction.new(Awsm::AST::Opcode::Nop).as(Awsm::AST::Instruction)]
    )

    # Add a table
    table_type = Awsm::Types::TableType.new(
      Awsm::Types::Limits.new(10_u32),
      Awsm::Types::ValueType::FuncRef
    )
    mod.tables << Awsm::AST::Table.new(table_type)

    # Add a declarative element segment (should not be initialized)
    mod.elements << Awsm::AST::Element.declarative(
      Awsm::Types::ValueType::FuncRef,
      [[Awsm::AST::RefFuncInstruction.new(0_u32).as(Awsm::AST::Instruction)]]
    )

    linker = Awsm::Runtime::Linker.new
    store = Awsm::Runtime::Store.new
    instance = Awsm::Runtime::ModuleInstance.new(store, mod, linker)

    # Table should remain empty (declarative element not copied)
    table = store.table(0_u32)
    table.get(0_u32).should be_nil
  end

  it "fills tables with the value of their initializer" do
    mod = Awsm::AST::Module.new
    mod.types << Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [] of Awsm::Types::ValueType)
    2.times { mod.functions << Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, [] of Awsm::AST::Instruction) }
    limits = Awsm::Types::Limits.new(3_u32)
    [Awsm::AST::RefFuncInstruction.new(1_u32), Awsm::AST::RefNullInstruction.new(Awsm::Types::HeapType.abstract(:func))].each do |init|
      mod.tables << Awsm::AST::Table.new(Awsm::Types::TableType.new(limits, Awsm::Types::ValueType::FuncRef), [init] of Awsm::AST::Instruction)
    end

    store = Awsm::Runtime::Store.new
    Awsm::Runtime::ModuleInstance.new(store, mod, Awsm::Runtime::Linker.new)
    (0_u32..2_u32).map { |index| store.table(0_u32).get(index) }.should eq([1, 1, 1])
    (0_u32..2_u32).map { |index| store.table(1_u32).get(index) }.should eq([nil, nil, nil])
  end
end
