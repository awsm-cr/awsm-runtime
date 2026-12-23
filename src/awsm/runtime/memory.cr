# Core WebAssembly runtime types including linear memory management.
#
# ```
# limits = Awsm::Types::Limits.new(min: 1_u32, max: 4_u32)
# mem = Awsm::Runtime::Memory.new(limits)
# mem.write_i32(0_u32, 42)
# mem.read_i32(0_u32) # => 42
# ```
module Awsm::Runtime
  # Byte-addressable WebAssembly linear memory organized in 64 KiB pages.
  #
  # Supports both standard 32-bit memories (up to 65,536 pages / 4 GiB) and
  # Wasm 3.0 `memory64` instances, bounds-checked little-endian typed loads/stores,
  # SIMD `v128` accesses, and optional mutex synchronization under `-Dmt`.
  #
  # ```
  # limits = Awsm::Types::Limits.new(min: 1_u32, max: 10_u32)
  # memory = Awsm::Runtime::Memory.new(limits)
  # memory.write_i32(0_u32, 1234)
  # memory.read_i32(0_u32) # => 1234
  # memory.grow(1_u32)     # => 1 (previous page count)
  # ```
  class Memory
    # Size of a single WebAssembly memory page in bytes (64 KiB).
    PAGE_SIZE = 65536_u32 # 64 KiB

    # Declared size limits (min/max pages and memory64 flag) for this memory.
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

    # Allocates a new linear memory with the given page `limits`.
    #
    # Parameters:
    # - `limits`: Minimum and optional maximum page counts (and `memory64?` flag)
    #
    # Raises `Error::ValidationError` if `max < min` or if `min`/`max` exceed the
    # architectural page limit (`65536` for 32-bit memory, `2^48` for memory64).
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

    # Returns `true` if this memory uses 64-bit addressing (`memory64`).
    def memory64? : Bool
      @limits.memory64?
    end

    # Returns the current memory size in 64 KiB pages as a `UInt32`.
    def size : UInt32
      with_lock do
        (@data.size.to_u64 // PAGE_SIZE).to_u32
      end
    end

    # Returns the current memory size in 64 KiB pages as a `UInt64` (for `memory64`).
    def size64 : UInt64
      with_lock do
        @data.size.to_u64 // PAGE_SIZE
      end
    end

    # Returns the current memory size in bytes.
    def byte_size : UInt64
      with_lock do
        @data.size.to_u64
      end
    end

    # Returns a raw pointer to the backing linear memory buffer.
    #
    # Used by the JIT engine for bounds-checked native memory accesses.
    # Invalidated if the memory is subsequently grown.
    # :nodoc:
    def unsafe_data_ptr : Pointer(UInt8)
      @data.to_unsafe
    end

    # Grows the memory by `delta` 64 KiB pages.
    #
    # Parameters:
    # - `delta`: Number of pages to append (zero-initialized)
    #
    # Returns the previous size in pages, or `-1` if growth fails (e.g., exceeds `limits.max`
    # or host allocation limits).
    def grow(delta : UInt32) : Int32
      grow64(delta.to_u64).to_i32
    end

    # Grows the memory by `delta` 64 KiB pages using 64-bit page counts (`memory64`).
    #
    # Parameters:
    # - `delta`: Number of pages to append (zero-initialized)
    #
    # Returns the previous size in pages as an `Int64`, or `-1_i64` on failure.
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

    # Reads a single byte at byte offset `addr`.
    #
    # Parameters:
    # - `addr`: Byte offset into linear memory
    #
    # Returns the `UInt8` value at `addr`.
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def read_byte(addr : UInt32) : UInt8
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr]
      end
    end

    # Writes a single byte `value` at byte offset `addr`.
    #
    # Parameters:
    # - `addr`: Byte offset into linear memory
    # - `value`: Byte value to write
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def write_byte(addr : UInt32, value : UInt8) : Nil
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr] = value
      end
    end

    # Reads a 128-bit SIMD vector (`V128`) in little-endian byte order at `addr`.
    #
    # Parameters:
    # - `addr`: Starting byte offset
    #
    # Returns the decoded `V128` vector.
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 16 > byte_size`.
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

    # Writes a 128-bit SIMD vector (`V128`) in little-endian byte order at `addr`.
    #
    # Parameters:
    # - `addr`: Starting byte offset
    # - `value`: The `V128` vector to write
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 16 > byte_size`.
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

    # Copies `buffer.size` bytes from linear memory starting at `addr` into `buffer`.
    #
    # Zero-length reads are always in-bounds.
    #
    # Parameters:
    # - `addr`: Starting byte offset in linear memory
    # - `buffer`: Destination byte slice to fill
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + buffer.size` overflows or exceeds `byte_size`.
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

    # Copies `buffer.size` bytes from `buffer` into linear memory starting at `addr`.
    #
    # Zero-length writes are always in-bounds.
    #
    # Parameters:
    # - `addr`: Starting byte offset in linear memory
    # - `buffer`: Source byte slice to write
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + buffer.size` overflows or exceeds `byte_size`.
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

    # Reads a little-endian 32-bit signed integer (`i32`) at `addr`.
    #
    # Parameters:
    # - `addr`: Starting byte offset
    #
    # Returns the decoded `Int32`.
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
    @[AlwaysInline]
    def read_i32(addr : UInt32) : Int32
      with_lock do
        if addr.to_u64 + 4_u64 > @data.size.to_u64
          raise Error::MemoryAccessOutOfBounds.new(addr, 4_u32, @data.size.to_u32)
        end
        (@data.to_unsafe + addr).as(Int32*).value
      end
    end

    # Reads an 8-bit signed integer at `addr` and sign-extends it to `Int32` (`i32.load8_s`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def read_i32_8s(addr : UInt32) : Int32
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr].to_i8.to_i32 # Sign extend from i8 to i32
      end
    end

    # Reads an 8-bit unsigned integer at `addr` and zero-extends it to `Int32` (`i32.load8_u`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def read_i32_8u(addr : UInt32) : Int32
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr].to_i32 # Zero extend from u8 to i32
      end
    end

    # Reads a little-endian 16-bit signed integer at `addr` and sign-extends it to `Int32` (`i32.load16_s`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 2 > byte_size`.
    def read_i32_16s(addr : UInt32) : Int32
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(Int16, @data[addr, 2]).to_i32 # Sign extend
      end
    end

    # Reads a little-endian 16-bit unsigned integer at `addr` and zero-extends it to `Int32` (`i32.load16_u`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 2 > byte_size`.
    def read_i32_16u(addr : UInt32) : Int32
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(UInt16, @data[addr, 2]).to_i32 # Zero extend
      end
    end

    # Writes a little-endian 32-bit integer (`i32.store`) at `addr`.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
    @[AlwaysInline]
    def write_i32(addr : UInt32, value : Int32) : Nil
      with_lock do
        if addr.to_u64 + 4_u64 > @data.size.to_u64
          raise Error::MemoryAccessOutOfBounds.new(addr, 4_u32, @data.size.to_u32)
        end
        (@data.to_unsafe + addr).as(Int32*).value = value
      end
    end

    # Writes the low 8 bits of `value` at `addr` (`i32.store8`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def write_i32_8(addr : UInt32, value : Int32) : Nil
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr] = (value & 0xFF).to_u8
      end
    end

    # Writes the low 16 bits of `value` in little-endian order at `addr` (`i32.store16`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 2 > byte_size`.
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

    # Reads a little-endian 64-bit signed integer (`i64.load`) at `addr`.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 8 > byte_size`.
    def read_i64(addr : UInt32) : Int64
      with_lock do
        size = 8_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(Int64, @data[addr, 8])
      end
    end

    # Reads an 8-bit signed integer at `addr` and sign-extends it to `Int64` (`i64.load8_s`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def read_i64_8s(addr : UInt32) : Int64
      with_lock do
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, @data.size.to_u32) if addr >= @data.size
        @data[addr].to_i8.to_i64 # Sign extend from i8 to i64
      end
    end

    # Reads an 8-bit unsigned integer at `addr` and zero-extends it to `Int64` (`i64.load8_u`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def read_i64_8u(addr : UInt32) : Int64
      with_lock do
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, @data.size.to_u32) if addr >= @data.size
        @data[addr].to_i64 # Zero extend from u8 to i64
      end
    end

    # Reads a little-endian 16-bit signed integer at `addr` and sign-extends it to `Int64` (`i64.load16_s`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 2 > byte_size`.
    def read_i64_16s(addr : UInt32) : Int64
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(Int16, @data[addr, 2]).to_i64 # Sign extend
      end
    end

    # Reads a little-endian 16-bit unsigned integer at `addr` and zero-extends it to `Int64` (`i64.load16_u`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 2 > byte_size`.
    def read_i64_16u(addr : UInt32) : Int64
      with_lock do
        size = 2_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, @data.size.to_u32) if end_addr < addr || end_addr > @data.size
        IO::ByteFormat::LittleEndian.decode(UInt16, @data[addr, 2]).to_i64 # Zero extend
      end
    end

    # Reads a little-endian 32-bit signed integer at `addr` and sign-extends it to `Int64` (`i64.load32_s`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
    def read_i64_32s(addr : UInt32) : Int64
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.decode(Int32, @data[addr, 4]).to_i64 # Sign extend
      end
    end

    # Reads a little-endian 32-bit unsigned integer at `addr` and zero-extends it to `Int64` (`i64.load32_u`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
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

    # Writes a little-endian 64-bit integer (`i64.store`) at `addr`.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 8 > byte_size`.
    def write_i64(addr : UInt32, value : Int64) : Nil
      with_lock do
        size = 8_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode(value, @data[addr, 8])
      end
    end

    # Writes the low 8 bits of `value` at `addr` (`i64.store8`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr >= byte_size`.
    def write_i64_8(addr : UInt32, value : Int64) : Nil
      with_lock do
        mem_size_u32 = @data.size.to_u32
        raise Error::MemoryAccessOutOfBounds.new(addr, 1_u32, mem_size_u32) if addr >= mem_size_u32
        @data[addr] = (value & 0xFF).to_u8
      end
    end

    # Writes the low 16 bits of `value` in little-endian order at `addr` (`i64.store16`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 2 > byte_size`.
    def write_i64_16(addr : UInt32, value : Int64) : Nil
      with_lock do
        size = 2_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode((value & 0xFFFF).to_u16!.unsafe_as(Int16), @data[addr, 2])
      end
    end

    # Writes the low 32 bits of `value` in little-endian order at `addr` (`i64.store32`).
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
    def write_i64_32(addr : UInt32, value : Int64) : Nil
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode((value & 0xFFFFFFFF).to_u32!.unsafe_as(Int32), @data[addr, 4])
      end
    end

    # Reads a little-endian IEEE 754 32-bit float (`f32.load`) at `addr`, preserving NaN bit patterns.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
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

    # Writes a little-endian IEEE 754 32-bit float (`f32.store`) at `addr`.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 4 > byte_size`.
    def write_f32(addr : UInt32, value : Float32) : Nil
      with_lock do
        size = 4_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode(value, @data[addr, 4])
      end
    end

    # Reads a little-endian IEEE 754 64-bit float (`f64.load`) at `addr`, preserving NaN bit patterns.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 8 > byte_size`.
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

    # Writes a little-endian IEEE 754 64-bit float (`f64.store`) at `addr`.
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `addr + 8 > byte_size`.
    def write_f64(addr : UInt32, value : Float64) : Nil
      with_lock do
        size = 8_u32
        mem_size_u32 = @data.size.to_u32
        end_addr = addr &+ size
        raise Error::MemoryAccessOutOfBounds.new(addr, size, mem_size_u32) if end_addr < addr || end_addr > mem_size_u32
        IO::ByteFormat::LittleEndian.encode(value, @data[addr, 8])
      end
    end

    # Returns the underlying linear memory backing slice directly (unsafe for concurrent growth).
    #
    # Intended for host functions that need direct zero-copy access to linear memory.
    def to_slice : Bytes
      with_lock do
        @data
      end
    end
  end
end
