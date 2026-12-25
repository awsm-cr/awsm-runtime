require "./spec_helper"

private alias Limits = Awsm::Types::Limits
private alias LibMap = Awsm::Asm::LibMap

# Whether the byte at *offset* from the base can be read. The system tells without
# a signal when it is asked to write from there.
private def readable?(memory : R::Memory, offset : UInt64) : Bool
  IO.pipe do |_, writer|
    LibC.write(writer.fd, (memory.cell.value.base + offset).as(Void*), 1) == 1
  end
end

# Whether everything from *offset* to the end of the reserved space is mapped.
# Leaves it inaccessible.
private def mapped?(memory : R::Memory, offset : UInt64) : Bool
  LibMap.mprotect((memory.cell.value.base + offset).as(Void*), memory.reserved - offset, LibMap::PROT_NONE) == 0
end

private def expect_reserved(memory : R::Memory, file = __FILE__, line = __LINE__) : Nil
  # The highest address, the highest offset that generated code does not guard.
  beyond = UInt32::MAX.to_u64 + Awsm::JIT::RESERVED_OFFSETS
  memory.cell.value.base.null?.should be_false, file: file, line: line
  memory.reserved.should be > beyond, file: file, line: line
  readable?(memory, memory.byte_size - 1).should be_true, file: file, line: line if memory.byte_size > 0
  {memory.byte_size, UInt32::MAX.to_u64, beyond}.each do |offset|
    readable?(memory, offset).should eq(offset < memory.byte_size), file: file, line: line
  end
  mapped?(memory, memory.byte_size).should be_true, file: file, line: line
end

describe R::Memory do
  it "owns whatever a 32-bit address and an offset without a guard lead to" do
    {Limits.new(0, 0), Limits.new(0, 1), Limits.new(1, 1), Limits.new(3), Limits.new(1, 65536)}.each do |limits|
      expect_reserved(R::Memory.new(limits))
      # Whatever else limits the size does not limit this.
      expect_reserved(R::Memory.new(limits, 3))
      expect_reserved(R::Memory.new(limits, shared: true)) if limits.max
    end
  end

  it "owns as much for memories of modules" do
    instance = instantiate(%[(module (memory (export "a") 0) (memory (export "b") 1 2) (memory (export "c") 1 1 shared))])
    %w[a b c].each { |name| expect_reserved(instance.exports[name].as(R::Memory)) }
  end

  it "keeps what is beyond the size inaccessible when it grows" do
    memory = R::Memory.new(Limits.new(0, 3))
    {1, 2}.each do |delta|
      memory.grow(delta).should_not be_nil
      expect_reserved(memory)
    end
    memory.grow(1).should be_nil
    memory.size.should eq 3
  end

  it "starts with zeros where another memory was" do
    # More than are kept for the next ones.
    2.times do
      memories = Array.new(R::Reservation::KEPT + 8) do
        memory = R::Memory.new(Limits.new(1, 2))
        memory.read(UInt64, 65528).should eq 0
        expect_reserved(memory)
        memory.grow(1).should eq 1
        memory.read(UInt64, 65536).should eq 0
        {65528, 65536}.each { |address| memory.write(address, UInt64::MAX) }
        memory
      end
      memories.map(&.cell.value.base).uniq!.size.should eq memories.size
      # As when they are collected.
      memories.each(&.finalize)
    end
  end

  it "reserves the maximum for 64-bit addresses" do
    R::Memory.new(Limits.new(1, 2, true)).reserved.should eq 2 * R::Memory::PAGE_SIZE
  end

  it "raises if there is no address space left" do
    expect_raises(Awsm::Error::RuntimeError, "Not enough address space for a memory of 1 pages") do
      R::Memory.new(Limits.new(1, 1_u64 << 47, true), 1_u64 << 47)
    end
  end
end
