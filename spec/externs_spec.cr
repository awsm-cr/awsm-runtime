require "./spec_helper"

private alias T = Awsm::Types

describe R::Memory do
  it "reads, writes and grows within its limits" do
    memory = R::Memory.new(T::Limits.new(1, 2))
    memory.write(65532, 0x01020304_u32)
    memory.read(UInt8, 65532).should eq 4
    memory.read(UInt32, 65532).should eq 0x01020304
    memory.write(0, "abc".to_slice)
    bytes = Bytes.new(3)
    memory.read(0, bytes)
    bytes.should eq "abc".to_slice
    {-1, 65533, 65536, UInt64::MAX}.each do |address|
      expect_trap("out of bounds memory access") { memory.read(UInt32, address) }
      expect_trap("out of bounds memory access") { memory.write(address, 1_u32) }
    end
    memory.write(65536, Bytes.empty)
    memory.grow(1).should eq 1
    memory.grow(1).should be_nil
    memory.grow(-1).should be_nil
    memory.size.should eq 2
    memory.byte_size.should eq 131072
    memory.type.limits.min.should eq 2
    memory.read(UInt32, 65536).should eq 0
    memory.read(UInt32, 65532).should eq 0x01020304
  end

  it "may be empty" do
    memory = R::Memory.new(T::Limits.new(0, 0))
    memory.grow(0).should eq 0
    memory.grow(1).should be_nil
    expect_trap("out of bounds memory access") { memory.read(UInt8, 0) }
  end
end

describe R::Table do
  it "stores references of its type" do
    table = R::Table.new(T::TableType.new(T::Limits.new(2, 4), T::ValueType::ExternRef), V.extern_ref(7))
    table[1].as_extern_ref.should eq 7
    table[0] = V.extern_ref(8)
    table[0].as_extern_ref.should eq 8
    expect_raises(Awsm::Error::Base) { table[0] = V.i32(1) }
    expect_trap("out of bounds table access") { table[2] }
    table.grow(1, V.extern_ref(9)).should eq 2
    table.grow(1).should eq 3
    table.grow(1).should be_nil
    table[2].as_extern_ref.should eq 9
    table[3].null?.should be_true
    table.size.should eq 4
  end
end

describe R::Global do
  it "checks types and mutability" do
    global = R::Global.new(T::GlobalType.new(T::ValueType::I32, true), V.i32(1))
    global.value = V.i32(2)
    global.value.should eq V.i32(2)
    expect_raises(Awsm::Error::Base) { global.value = V.i64(2_i64) }
    constant = R::Global.new(T::GlobalType.new(T::ValueType::I32, false), V.i32(1))
    expect_raises(Awsm::Error::RuntimeError, "immutable") { constant.value = V.i32(2) }
  end

  it "rejects host globals and tables with a type of some module" do
    type = T::ValueType.ref(0_u32)
    expect_raises(Awsm::Error::RuntimeError, "cannot refer to") { R::Global.new(T::GlobalType.new(type, false), V.null(:func_ref)) }
    expect_raises(Awsm::Error::RuntimeError, "cannot refer to") { R::Table.new(T::TableType.new(T::Limits.new(1, 1), type), V.null(:func_ref)) }
  end
end
