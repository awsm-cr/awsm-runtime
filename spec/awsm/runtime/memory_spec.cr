require "../../spec_helper"

describe Awsm::Runtime::Memory do
  describe ".new" do
    it "creates memory with initial pages" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.size.should eq(1)
      memory.byte_size.should eq(65536)
    end

    it "creates memory with multiple initial pages" do
      limits = Awsm::Types::Limits.new(min: 3_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.size.should eq(3)
      memory.byte_size.should eq(196608) # 3 * 65536
    end

    it "rejects max less than min" do
      expect_raises(Awsm::Error::ValidationError, /max.*less than min/) do
        limits = Awsm::Types::Limits.new(min: 5_u32, max: 3_u32)
        Awsm::Runtime::Memory.new(limits)
      end
    end

    it "rejects max exceeding absolute maximum" do
      expect_raises(Awsm::Error::ValidationError, /exceeds maximum pages/) do
        limits = Awsm::Types::Limits.new(min: 1_u32, max: 65537_u32)
        Awsm::Runtime::Memory.new(limits)
      end
    end
  end

  describe "#read_byte and #write_byte" do
    it "reads and writes single bytes" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_byte(0_u32, 42_u8)
      memory.read_byte(0_u32).should eq(42)

      memory.write_byte(100_u32, 255_u8)
      memory.read_byte(100_u32).should eq(255)
    end

    it "raises on out of bounds read" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        memory.read_byte(65536_u32)
      end
    end

    it "raises on out of bounds write" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        memory.write_byte(65536_u32, 42_u8)
      end
    end
  end

  describe "#read and #write" do
    it "reads and writes byte buffers" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      data = Bytes[1, 2, 3, 4, 5]
      memory.write(0_u32, data)

      buffer = Bytes.new(5)
      memory.read(0_u32, buffer)
      buffer.should eq(data)
    end

    it "raises on buffer read out of bounds" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      buffer = Bytes.new(10)
      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        memory.read(65530_u32, buffer) # Would read past end
      end
    end

    it "raises on buffer write out of bounds" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      data = Bytes.new(10)
      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        memory.write(65530_u32, data) # Would write past end
      end
    end
  end

  describe "#read_i32 and #write_i32" do
    it "reads and writes i32 values" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_i32(0_u32, 42)
      memory.read_i32(0_u32).should eq(42)

      memory.write_i32(4_u32, -123456)
      memory.read_i32(4_u32).should eq(-123456)
    end

    it "uses little-endian encoding" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_i32(0_u32, 0x12345678)
      memory.read_byte(0_u32).should eq(0x78)
      memory.read_byte(1_u32).should eq(0x56)
      memory.read_byte(2_u32).should eq(0x34)
      memory.read_byte(3_u32).should eq(0x12)
    end

    it "raises on out of bounds access" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      expect_raises(Awsm::Error::MemoryAccessOutOfBounds) do
        memory.read_i32(65533_u32) # Would read 4 bytes past end
      end
    end
  end

  describe "#read_i64 and #write_i64" do
    it "reads and writes i64 values" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_i64(0_u32, 0x123456789ABCDEF0_i64)
      memory.read_i64(0_u32).should eq(0x123456789ABCDEF0_i64)

      memory.write_i64(8_u32, -9876543210_i64)
      memory.read_i64(8_u32).should eq(-9876543210_i64)
    end
  end

  describe "#read_f32 and #write_f32" do
    it "reads and writes f32 values" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_f32(0_u32, 3.14159_f32)
      memory.read_f32(0_u32).should be_close(3.14159_f32, 0.00001)

      memory.write_f32(4_u32, -123.456_f32)
      memory.read_f32(4_u32).should be_close(-123.456_f32, 0.001)
    end
  end

  describe "#read_f64 and #write_f64" do
    it "reads and writes f64 values" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_f64(0_u32, Math::PI)
      memory.read_f64(0_u32).should be_close(Math::PI, 0.0000001)

      memory.write_f64(8_u32, -123.456789)
      memory.read_f64(8_u32).should be_close(-123.456789, 0.0000001)
    end
  end

  describe "#grow" do
    it "grows memory by delta pages" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: 10_u32)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.size.should eq(1)
      old_size = memory.grow(2_u32)

      old_size.should eq(1)
      memory.size.should eq(3)
      memory.byte_size.should eq(196608) # 3 * 65536
    end

    it "preserves existing data when growing" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: 10_u32)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_i32(0_u32, 42)
      memory.write_i32(100_u32, 12345)

      memory.grow(1_u32)

      memory.read_i32(0_u32).should eq(42)
      memory.read_i32(100_u32).should eq(12345)
    end

    it "allows access to newly allocated pages" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: 10_u32)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.grow(1_u32)

      # Can now write to second page
      memory.write_i32(65536_u32, 999)
      memory.read_i32(65536_u32).should eq(999)
    end

    it "returns -1 when exceeding max" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: 2_u32)
      memory = Awsm::Runtime::Memory.new(limits)

      result = memory.grow(2_u32) # Would go to 3 pages, exceeds max of 2
      result.should eq(-1)
      memory.size.should eq(1) # Size unchanged
    end

    it "returns -1 when exceeding absolute maximum" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      result = memory.grow(65536_u32) # Would exceed 2^16 pages
      result.should eq(-1)
      memory.size.should eq(1) # Size unchanged
    end

    it "allows growth up to max" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: 5_u32)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.grow(4_u32).should eq(1)
      memory.size.should eq(5)

      # Further growth should fail
      memory.grow(1_u32).should eq(-1)
      memory.size.should eq(5)
    end
  end

  describe "#to_slice" do
    it "provides direct access to memory bytes" do
      limits = Awsm::Types::Limits.new(min: 1_u32, max: nil)
      memory = Awsm::Runtime::Memory.new(limits)

      memory.write_byte(0_u32, 42_u8)
      memory.write_byte(1_u32, 43_u8)

      slice = memory.to_slice
      slice[0].should eq(42)
      slice[1].should eq(43)
    end
  end
end
