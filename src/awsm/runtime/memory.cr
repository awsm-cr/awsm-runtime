module Awsm::Runtime
  # Linear memory implementation for WebAssembly
  # Organized in 64KB pages, byte-addressable
  class Memory
    PAGE_SIZE = 65536_u32 # 64 KiB

    getter limits : Types::Limits
    @data : Bytes

    {% if flag?(:mt) %}
      @mutex : Mutex = Mutex.new

      private def with_lock(&block)
        @mutex.synchronize { yield }
      end
    {% else %}
      private def with_lock(&block)
        yield
      end
    {% end %}

    def initialize(@limits : Types::Limits)
      max_allowed = @limits.memory64? ? (1_u64 << 48) : 65536_u64
      # Validate limits
      if max = @limits.max
        if max < @limits.min
          raise Error::ValidationError.new("Memory max (#{max}) is less than min (#{@limits.min})")
        end
        if max > max_allowed
          raise Error::ValidationError.new("Memory max (#{max}) exceeds maximum pages (#{max_allowed})")
        end
      end
      if @limits.min > max_allowed
        raise Error::ValidationError.new("Memory min (#{@limits.min}) exceeds maximum pages (#{max_allowed})")
      end

      # Allocate initial pages
      initial_bytes = (@limits.min * PAGE_SIZE).to_i32
      @data = initial_bytes > 0 ? Bytes.new(initial_bytes) : Bytes.empty
    end

    def memory64? : Bool
      @limits.memory64?
    end

    # Get current size in pages
    def size : UInt32
      with_lock do
        (@data.size.to_u64 // PAGE_SIZE).to_u32
      end
    end

    # Get current size in pages as UInt64 (for memory64)
    def size64 : UInt64
      with_lock do
        @data.size.to_u64 // PAGE_SIZE
      end
    end

    # Get current size in bytes
    def byte_size : UInt64
      with_lock do
        @data.size.to_u64
      end
    end

    # Raw pointer to linear memory backing buffer (for sandboxed bounds-checked JIT access)
    def unsafe_data_ptr : Pointer(UInt8)
      @data.to_unsafe
    end

    # Grow memory by delta pages
    # Returns previous size in pages, or -1 on failure
    def grow(delta : UInt32) : Int32
      grow64(delta.to_u64).to_i32
    end

    # Grow memory by delta pages (64-bit)
    # Returns previous size in pages, or -1_i64 on failure
    def grow64(delta : UInt64) : Int64
      with_lock do
        current_pages = @data.size.to_u64 // PAGE_SIZE
        # Check overflow
        return -1_i64 if delta > UInt64::MAX - current_pages
        new_pages = current_pages + delta

        # Check if growth exceeds max
        if max = @limits.max
          return -1_i64 if new_pages > max
        end

        # Check if growth exceeds absolute maximum
        max_allowed = @limits.memory64? ? (1_u64 << 48) : 65536_u64
        return -1_i64 if new_pages > max_allowed

        # Guard against host allocation overflow (Bytes uses Int32 size in Crystal)
        return -1_i64 if new_pages > (Int32::MAX.to_u64 // PAGE_SIZE)

        # Allocate new memory
        new_bytes = new_pages * PAGE_SIZE
        begin
          new_data = Bytes.new(new_bytes.to_i32)
        rescue
          return -1_i64
        end

        # Copy existing data
        @data.copy_to(new_data)

        # Replace data
        @data = new_data

        current_pages.to_i64
      end
    end

    # Read a single byte
    def read_byte(addr : UInt32) : UInt8
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr]
      end
    end

    # Write a single byte
    def write_byte(addr : UInt32, value : UInt8) : Nil
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr] = value
      end
    end

    # Read a 128-bit SIMD vector (little-endian)
    def read_v128(addr : UInt32) : V128
      with_lock do
        mem_size = @data.size.to_u64
        if addr.to_u64 + 16_u64 > mem_size
          raise Error::MemoryAccessOutOfBounds.new(addr, 16_u32, @data.size.to_u32)
        end
        lo = IO::ByteFormat::LittleEndian.decode(UInt64, @data[addr, 8])
        hi = IO::ByteFormat::LittleEndian.decode(UInt64, @data[addr + 8, 8])
        V128.new(lo, hi)
      end
    end

    # Write a 128-bit SIMD vector (little-endian)
    def write_v128(addr : UInt32, value : V128) : Nil
      with_lock do
        mem_size = @data.size.to_u64
        if addr.to_u64 + 16_u64 > mem_size
          raise Error::MemoryAccessOutOfBounds.new(addr, 16_u32, @data.size.to_u32)
        end
        IO::ByteFormat::LittleEndian.encode(value.lo, @data[addr, 8])
        IO::ByteFormat::LittleEndian.encode(value.hi, @data[addr + 8, 8])
      end
    end

    # Read bytes into a buffer
    def read(addr : UInt32, buffer : Bytes) : Nil
      with_lock do
        # Bounds semantics:
        # - Access size 0 is always in-bounds (even at end of memory).
        # - Otherwise, require: addr + size <= mem_size, trapping on wrap or overflow.
        size_u32 = buffer.size.to_u32
        mem_size_u32 = @data.size.to_u32

        return if size_u32 == 0_u32

        end_addr = addr &+ size_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if end_addr < addr
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if addr > mem_size_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if end_addr > mem_size_u32

        buffer.copy_from(@data[addr, buffer.size])
      end
    end

    # Write bytes from a buffer
    def write(addr : UInt32, buffer : Bytes) : Nil
      with_lock do
        # Bounds semantics:
        # - Access size 0 is always in-bounds (even at end of memory).
        # - Otherwise, require: addr + size <= mem_size, trapping on wrap or overflow.
        size_u32 = buffer.size.to_u32
        mem_size_u32 = @data.size.to_u32

        return if size_u32 == 0_u32

        end_addr = addr &+ size_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if end_addr < addr
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if addr > mem_size_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if end_addr > mem_size_u32

        buffer.copy_to(@data[addr, buffer.size])
      end
    end

    # Read an i32 (little-endian)
    @[AlwaysInline]
    def read_i32(addr : UInt32) : Int32
      with_lock do
        if addr.to_u64 + 4_u64 > @data.size.to_u64
          raise Error::MemoryAccessOutOfBounds.new(addr, 4_u32, @data.size.to_u32)
        end
        (@data.to_unsafe + addr).as(Int32*).value
      end
    end

    # Read i32 from 8-bit signed
    def read_i32_8s(addr : UInt32) : Int32
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr].to_i8.to_i32 # Sign extend from i8 to i32
      end
    end

    # Read i32 from 8-bit unsigned
    def read_i32_8u(addr : UInt32) : Int32
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr].to_i32 # Zero extend from u8 to i32
      end
    end

    # Read i32 from 16-bit signed
    def read_i32_16s(addr : UInt32) : Int32
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(Int16, @data[addr, 2]).to_i32 # Sign extend
      end
    end

    # Read i32 from 16-bit unsigned
    def read_i32_16u(addr : UInt32) : Int32
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(UInt16, @data[addr, 2]).to_i32 # Zero extend
      end
    end

    # Write an i32 (little-endian)
    @[AlwaysInline]
    def write_i32(addr : UInt32, value : Int32) : Nil
      with_lock do
        if addr.to_u64 + 4_u64 > @data.size.to_u64
          raise Error::MemoryAccessOutOfBounds.new(addr, 4_u32, @data.size.to_u32)
        end
        (@data.to_unsafe + addr).as(Int32*).value = value
      end
    end

    # Write i32 as 8-bit
    def write_i32_8(addr : UInt32, value : Int32) : Nil
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr] = (value & 0xFF).to_u8
      end
    end

    # Write i32 as 16-bit
    def write_i32_16(addr : UInt32, value : Int32) : Nil
      with_lock do
        size_u32 = 2_u32
        mem_size_u32 = @data.size.to_u32

        end_addr = addr &+ size_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if end_addr < addr
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if addr > mem_size_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, size_u32, mem_size_u32) if end_addr > mem_size_u32

        IO::ByteFormat::LittleEndian.encode((value & 0xFFFF).to_u16!.unsafe_as(Int16), @data[addr, 2])
      end
    end

    # Read an i64 (little-endian)
    def read_i64(addr : UInt32) : Int64
      with_lock do
        size = 8_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(Int64, @data[addr, 8])
      end
    end

    # Read i64 from 8-bit signed
    def read_i64_8s(addr : UInt32) : Int64
      with_lock do
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, @data.size.to_u32) if addr >= @data.size
        @data[addr].to_i8.to_i64 # Sign extend from i8 to i64
      end
    end

    # Read i64 from 8-bit unsigned
    def read_i64_8u(addr : UInt32) : Int64
      with_lock do
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, @data.size.to_u32) if addr >= @data.size
        @data[addr].to_i64 # Zero extend from u8 to i64
      end
    end

    # Read i64 from 16-bit signed
    def read_i64_16s(addr : UInt32) : Int64
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(Int16, @data[addr, 2]).to_i64 # Sign extend
      end
    end

    # Read i64 from 16-bit unsigned
    def read_i64_16u(addr : UInt32) : Int64
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(UInt16, @data[addr, 2]).to_i64 # Zero extend
      end
    end

    # Read i64 from 32-bit signed
    def read_i64_32s(addr : UInt32) : Int64
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.decode(Int32, @data[addr, 4]).to_i64 # Sign extend
      end
    end

    # Read i64 from 32-bit unsigned
    def read_i64_32u(addr : UInt32) : Int64
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32

        # Zero extend i32 payload into i64 without overflow-checking conversions.
        u32 = IO::ByteFormat::LittleEndian.decode(UInt32, @data[addr, 4])
        u32.to_u64.unsafe_as(Int64)
      end
    end

    # Write an i64 (little-endian)
    def write_i64(addr : UInt32, value : Int64) : Nil
      with_lock do
        size = 8_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode(value, @data[addr, 8])
      end
    end

    # Write i64 as 8-bit
    def write_i64_8(addr : UInt32, value : Int64) : Nil
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr] = (value & 0xFF).to_u8
      end
    end

    # Write i64 as 16-bit
    def write_i64_16(addr : UInt32, value : Int64) : Nil
      with_lock do
        size = 2_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode((value & 0xFFFF).to_u16!.unsafe_as(Int16), @data[addr, 2])
      end
    end

    # Write i64 as 32-bit
    def write_i64_32(addr : UInt32, value : Int64) : Nil
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode((value & 0xFFFFFFFF).to_u32!.unsafe_as(Int32), @data[addr, 4])
      end
    end

    # Read an f32 (little-endian)
    def read_f32(addr : UInt32) : Float32
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32

        # Decode raw IEEE754 bits (do not perform numeric parsing)
        bits = IO::ByteFormat::LittleEndian.decode(UInt32, @data[addr, 4])
        bits.unsafe_as(Float32)
      end
    end

    # Write an f32 (little-endian)
    def write_f32(addr : UInt32, value : Float32) : Nil
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode(value, @data[addr, 4])
      end
    end

    # Read an f64 (little-endian)
    def read_f64(addr : UInt32) : Float64
      with_lock do
        size = 8_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32

        # Decode raw IEEE754 bits (do not perform numeric parsing)
        bits = IO::ByteFormat::LittleEndian.decode(UInt64, @data[addr, 8])
        bits.unsafe_as(Float64)
      end
    end

    # Write an f64 (little-endian)
    def write_f64(addr : UInt32, value : Float64) : Nil
      with_lock do
        size = 8_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode(value, @data[addr, 8])
      end
    end

    # Direct access to memory bytes (unsafe, for host functions)
    def to_slice : Bytes
      with_lock do
        @data
      end
    end
  end
end
