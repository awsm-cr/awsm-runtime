module Awsm::Runtime
  # :nodoc:
  # Address space for memories. All of it is inaccessible until pages are
  # committed, and nothing else in the process is ever placed there.
  #
  # Some systems take many times longer to map or unmap what a memory with 32-bit
  # addresses needs than to do everything else for an instance. So a few of these
  # are kept for the next memories. Takes no locks, because finalizers use it.
  module Reservation
    # Most that are kept. They take address space, but no memory.
    KEPT = 64

    # Addresses of these, or 0.
    private SLOTS = Pointer(Atomic(UInt64)).malloc(KEPT)

    # Returns the address of *size* bytes, or nil if there is no room.
    def self.take(size : UInt64) : UInt8*?
      if size == JIT::RESERVED_MEMORY && (base = take_kept)
        return base
      end
      2.times do
        base = Asm::LibMap.mmap(Pointer(Void).null, size, Asm::LibMap::PROT_NONE, FLAGS, -1, 0)
        return base.as(UInt8*) if base.address != UInt64::MAX
        # Memories that are no longer used may still hold address space.
        GC.collect
        while base = take_kept
          unmap(base, JIT::RESERVED_MEMORY)
        end
      end
    end

    # Gives back what `take` returned. Only the first *used* bytes were ever made
    # accessible.
    def self.give(base : UInt8*, size : UInt64, used : UInt64) : Nil
      return unmap(base, size) unless size == JIT::RESERVED_MEMORY && kept_free? && clear(base, used)
      each_kept do |slot|
        return if slot.value.compare_and_set(0_u64, base.address)[1]
      end
      unmap(base, size)
    end

    # Bytes of memories that were made accessible, and those of them since the last
    # time that `account` collected garbage.
    @@accessible = Atomic(UInt64).new(0_u64)
    @@recent = Atomic(UInt64).new(0_u64)

    # Bytes that may always be made accessible in between.
    private LEAST = 128_u64 << 20

    # Notes that *size* more bytes are about to be accessible. The collector cannot
    # know how large the memories are that it could free, so this makes it look
    # whenever there was half as much again.
    def self.account(size : UInt64) : Nil
      total = @@accessible.add(size) + size
      return if @@recent.add(size) + size < Math.max(LEAST, Math.max(total // 3, GC.stats.heap_size // 4))
      @@recent.set(0_u64)
      GC.collect
    end

    # Bytes of all memories that are accessible. Only for tests.
    def self.accessible : UInt64
      @@accessible.get
    end

    # Undoes `account` when a memory is freed.
    def self.discount(size : UInt64) : Nil
      @@accessible.sub(size)
    end

    # `mmap` flags for private anonymous address-space reservations.
    private FLAGS = Asm::LibMap::MAP_PRIVATE | Asm::LibMap::MAP_ANON | Asm::LibMap::MAP_RESERVE

    # Replaces the pages with new ones, which are inaccessible, and zero after that.
    private def self.clear(base : UInt8*, used : UInt64) : Bool
      return true if used == 0
      Asm::LibMap.mmap(base.as(Void*), used, Asm::LibMap::PROT_NONE, FLAGS | Asm::LibMap::MAP_FIXED, -1, 0) == base.as(Void*)
    end

    # Releases a previously mapped reservation back to the operating system.
    private def self.unmap(base : UInt8*, size : UInt64) : Nil
      Asm::LibMap.munmap(base.as(Void*), size)
    end

    # Claims and returns a cached reservation from `SLOTS`, or nil if none is available.
    private def self.take_kept : UInt8*?
      each_kept do |slot|
        next if slot.value.get(:relaxed) == 0
        address = slot.value.swap(0_u64)
        return Pointer(UInt8).new(address) if address != 0
      end
    end

    # Returns true if at least one slot in `SLOTS` is currently empty.
    private def self.kept_free? : Bool
      each_kept { |slot| return true if slot.value.get(:relaxed) == 0 }
      false
    end

    # Yields a pointer to each atomic slot in `SLOTS`.
    private def self.each_kept(& : Atomic(UInt64)* ->) : Nil
      KEPT.times { |i| yield SLOTS + i }
    end
  end
end
