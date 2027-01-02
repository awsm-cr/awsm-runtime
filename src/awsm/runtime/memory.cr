require "./reservation"
require "./waiters"

module Awsm::Runtime
  # A linear memory.
  #
  # Address space for the maximum size is reserved up front, so growing never
  # moves the contents and pages use no physical memory until they are touched.
  #
  # A memory with 32-bit addresses always reserves a little more than 4 GiB,
  # whatever its maximum is, because that also keeps speculative execution inside.
  # If the process has no room for that, creating a memory raises
  # `Error::RuntimeError`. A limit on address space (`ulimit -v`) must allow it. A
  # process usually has room for about 32,000 such memories, but only for about 120
  # on systems that give it 39 bits of address space, like some for small Arm boards.
  #
  # ```
  # memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1, 2))
  # memory.write(0, 42_u32)
  # memory.read(UInt32, 0) # => 42
  # memory.grow(1)         # => 1
  # ```
  #
  # A *shared* memory can be imported by instances of any number of stores, which
  # may then run in different fibers and threads at the same time:
  #
  # ```
  # memory = Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1, 2), shared: true)
  # linker.define("env", "memory", memory)
  # ```
  #
  # `#read` and `#write` are not atomic. Do not use them on something that
  # WebAssembly may be writing at the same time.
  class Memory
    # Size of one WebAssembly linear memory page in bytes (64 KiB).
    PAGE_SIZE = 65536_u64

    # Most pages of a memory with 32-bit addresses.
    MAX_PAGES = 65536_u64

    # :nodoc:
    # Pointer to the JIT ABI memory descriptor holding base address and byte size.
    getter cell : Abi::Memory*
    # :nodoc:
    # How many bytes from the base on belong to the memory, accessible or not.
    getter reserved = 0_u64
    # How many of these may be accessible: more than the size if growing failed.
    @used = 0_u64
    @max_pages : UInt64
    # :nodoc:
    # Fibers waiting for a `memory.atomic.notify`, if the memory is shared.
    getter waiters : Waiters?

    # Creates a zeroed memory. *max_pages* bounds it in addition to *limits*,
    # which need a maximum if the memory is *shared*.
    def self.new(limits : Types::Limits, max_pages : UInt64 = MAX_PAGES, *, shared : Bool = false) : Memory
      new(limits, max_pages, Space::Claim.unlimited, shared)
    end

    # :nodoc:
    # Creates a memory bounded by *limits*, *max_pages*, and *claim*, reserving
    # address space and committing the initial pages.
    def initialize(@limits : Types::Limits, max_pages : UInt64, @claim : Space::Claim, shared : Bool)
      if shared
        raise Error::RuntimeError.new("Shared memory must have a maximum size") unless @limits.max
        @waiters = Waiters.new
      end
      max_pages = Math.min(max_pages, MAX_PAGES) unless @limits.memory64?
      if @limits.min > max_pages
        raise Error::RuntimeError.new("Memory of #{@limits.min} pages exceeds the limit of #{max_pages}")
      end
      @max_pages = Math.min(@limits.max || UInt64::MAX, max_pages)
      @cell = Pointer(Abi::Memory).malloc(1)
      raise out_of_memory if @max_pages > UInt64::MAX // PAGE_SIZE
      @lock = Sync::RWLock.new
      space = @limits.memory64? ? @max_pages * PAGE_SIZE : JIT::RESERVED_MEMORY
      return if space == 0
      @claim.grow!(@limits.min * PAGE_SIZE)
      @cell.value.base = Reservation.take(space) || raise out_of_memory
      @reserved = space
      return if commit(@limits.min)
      # An object that was not completed is not finalized.
      finalize
      raise out_of_memory
    end

    # Builds a `Error::RuntimeError` reporting insufficient address space for this memory.
    private def out_of_memory : Error::RuntimeError
      least = " (at least #{JIT::RESERVED_MEMORY} bytes)" unless @limits.memory64?
      Error::RuntimeError.new("Not enough address space for a memory of #{@limits.min} pages#{least}")
    end

    # Makes the first *pages* accessible.
    private def commit(pages : UInt64) : Bool
      size = pages * PAGE_SIZE
      old = byte_size
      return true if size == old
      # Growing by more may have failed before.
      if size > @used
        Reservation.account(size - @used)
        @used = size
      end
      access = Asm::LibMap::PROT_READ | Asm::LibMap::PROT_WRITE
      added = (@cell.value.base + old).as(Void*)
      if Asm::LibMap.mprotect(added, size - old, access) != 0
        # Whatever is not part of the memory has to stay inaccessible.
        Asm::LibMap.mprotect(added, size - old, Asm::LibMap::PROT_NONE)
        return false
      end
      # Whoever sees the new size, in generated code too, can use the pages.
      Atomic::Ops.store(size_pointer, size, :release, true)
      true
    end

    # Returns a pointer to the byte-size field inside `@cell` for atomic loads and stores.
    private def size_pointer : UInt64*
      (@cell.as(UInt8*) + offsetof(Abi::Memory, @size)).as(UInt64*)
    end

    # Type of the memory, with its current size as minimum.
    def type : Types::MemType
      Types::MemType.new(Types::Limits.new(size, @limits.max, @limits.memory64?), shared?)
    end

    # Whether several threads may use the memory at the same time.
    def shared? : Bool
      !@waiters.nil?
    end

    # Size in pages.
    def size : UInt64
      byte_size // PAGE_SIZE
    end

    # Size in bytes.
    def byte_size : UInt64
      Atomic::Ops.load(size_pointer, :acquire, true)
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

    # :nodoc:
    # Pointer to *length* bytes at *address*, which must be in bounds.
    def at(address : Int, length : Int) : UInt8*
      range(address, length)[0]
    end

    # :nodoc:
    # Like `#at`, with the length. A processor that guesses that the range is in
    # bounds gets an empty one if it is not.
    def range(address : Int, length : Int) : {UInt8*, UInt64}
      size = byte_size
      if address < 0 || address > size || length > size - address
        raise Traps.for(JIT::TrapCode::MemoryOutOfBounds)
      end
      Asm::Speculation.range(@cell.value.base, address.to_u64!, length.to_u64!, size)
    end

    # :nodoc:
    # Releases the reserved address space and updates global accessible-memory accounting.
    def finalize
      if @reserved > 0
        Reservation.give(@cell.value.base, @reserved, @used)
        Reservation.discount(@used)
      end
      @reserved = 0_u64
    end
  end
end
