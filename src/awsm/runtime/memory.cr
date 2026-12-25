module Awsm::Runtime
  # A linear memory.
  #
  # Address space for the maximum size is reserved up front, so growing never
  # moves the contents and pages use no physical memory until they are touched.
  #
  # ```
  # memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1, 2))
  # memory.write(0, 42_u32)
  # memory.read(UInt32, 0) # => 42
  # memory.grow(1)         # => 1
  # ```
  class Memory
    PAGE_SIZE = 65536_u64

    # Most pages of a memory with 32-bit addresses.
    MAX_PAGES = 65536_u64

    # :nodoc:
    getter cell : Abi::Memory*
    @reserved = 0_u64
    @max_pages : UInt64

    # Creates a zeroed memory. *max_pages* bounds it in addition to *limits*.
    def self.new(limits : Types::Limits, max_pages : UInt64 = MAX_PAGES) : Memory
      new(limits, max_pages, Space::Claim.unlimited)
    end

    # :nodoc:
    def initialize(@limits : Types::Limits, max_pages : UInt64, @claim : Space::Claim)
      max_pages = Math.min(max_pages, MAX_PAGES) unless @limits.memory64?
      if @limits.min > max_pages
        raise Error::RuntimeError.new("Memory of #{@limits.min} pages exceeds the limit of #{max_pages}")
      end
      @max_pages = Math.min(@limits.max || UInt64::MAX, max_pages)
      @cell = Pointer(Abi::Memory).malloc(1)
      raise out_of_memory if @max_pages > UInt64::MAX // PAGE_SIZE
      @lock = Sync::RWLock.new
      return if @max_pages == 0
      @claim.grow!(@limits.min * PAGE_SIZE)
      @cell.value.base = reserve(@max_pages * PAGE_SIZE)
      return if commit(@limits.min)
      # An object that was not completed is not finalized.
      Asm::LibMap.munmap(@cell.value.base.as(Void*), @reserved)
      raise out_of_memory
    end

    private def out_of_memory : Error::RuntimeError
      Error::RuntimeError.new("Not enough address space for a memory of #{@limits.min} pages")
    end

    private def reserve(size : UInt64) : UInt8*
      flags = Asm::LibMap::MAP_PRIVATE | Asm::LibMap::MAP_ANON | Asm::LibMap::MAP_RESERVE
      2.times do
        address = Asm::LibMap.mmap(Pointer(Void).null, size, Asm::LibMap::PROT_NONE, flags, -1, 0)
        if address.address != UInt64::MAX
          @reserved = size
          return address.as(UInt8*)
        end
        # Memories that are no longer used may still hold address space.
        GC.collect
      end
      raise out_of_memory
    end

    # Makes the first *pages* accessible.
    private def commit(pages : UInt64) : Bool
      size = pages * PAGE_SIZE
      old = @cell.value.size
      return true if size == old
      access = Asm::LibMap::PROT_READ | Asm::LibMap::PROT_WRITE
      return false if Asm::LibMap.mprotect((@cell.value.base + old).as(Void*), size - old, access) != 0
      @cell.value.size = size
      true
    end

    # Type of the memory, with its current size as minimum.
    def type : Types::MemType
      Types::MemType.new(Types::Limits.new(size, @limits.max, @limits.memory64?))
    end

    # Size in pages.
    def size : UInt64
      byte_size // PAGE_SIZE
    end

    # Size in bytes.
    def byte_size : UInt64
      @cell.value.size
    end

    # Adds *delta* pages of zeros and returns the old size in pages, or nil if
    # the memory cannot grow that much.
    def grow(delta : Int) : UInt64?
      @lock.write do
        old = size
        next if delta < 0 || delta > @max_pages - old
        added = delta.to_u64 * PAGE_SIZE
        next unless @claim.grow(added)
        next old if commit(old + delta.to_u64)
        @claim.shrink(added)
        nil
      end
    end

    # Copies bytes from *address* on into *buffer*.
    def read(address : Int, buffer : Bytes) : Nil
      at(address, buffer.size).copy_to(buffer.to_unsafe, buffer.size)
    end

    # Copies *bytes* to *address*.
    def write(address : Int, bytes : Bytes) : Nil
      at(address, bytes.size).copy_from(bytes.to_unsafe, bytes.size)
    end

    # Reads a little endian number.
    def read(type : T.class, address : Int) : T forall T
      IO::ByteFormat::LittleEndian.decode(T, at(address, sizeof(T)).to_slice(sizeof(T)))
    end

    # Writes a little endian number.
    def write(address : Int, value : Int::Primitive | Float::Primitive) : Nil
      IO::ByteFormat::LittleEndian.encode(value, at(address, sizeof(typeof(value))).to_slice(sizeof(typeof(value))))
    end

    # Pointer to *length* bytes at *address*, which must be in bounds.
    private def at(address : Int, length : Int) : UInt8*
      size = byte_size
      if address < 0 || address > size || length > size - address
        raise Traps.for(JIT::TrapCode::MemoryOutOfBounds)
      end
      @cell.value.base + address
    end

    # :nodoc:
    def finalize
      Asm::LibMap.munmap(@cell.value.base.as(Void*), @reserved) if @reserved > 0
    end
  end
end
