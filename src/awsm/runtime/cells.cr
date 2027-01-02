module Awsm::Runtime
  # :nodoc:
  #
  # Accesses to what other threads may be using at the same time: the contents of
  # shared globals, tables, structs and arrays. None of them reads or writes only
  # a part of a value, which `memcpy` does not promise.
  module Cells
    # The word at *cell*, and everything visible that was written before it.
    def self.load(cell : UInt64*) : UInt64
      Atomic::Ops.load(cell, :sequentially_consistent, true)
    end

    # Writes a word, and makes everything visible that was written before.
    def self.store(cell : UInt64*, word : UInt64) : Nil
      Atomic::Ops.store(cell, word, :sequentially_consistent, true)
    end

    # Makes what this thread wrote before visible to whoever sees an address that it
    # writes after this.
    def self.publish : Nil
      Atomic.fence(:release)
    end

    # Copies *size* bytes of values stored as *storage*. The ranges may overlap.
    def self.copy(target : UInt8*, source : UInt8*, size : UInt64, storage : JIT::Storage) : Nil
      count = size >> storage.shift
      case storage
      in .i8?   then target.move_from(source, size)
      in .i16?  then copy(target.as(UInt16*), source.as(UInt16*), count)
      in .b32?  then copy(target.as(UInt32*), source.as(UInt32*), count)
      in .b64?  then copy(target.as(UInt64*), source.as(UInt64*), count)
      in .b128? then copy(target.as(UInt64*), source.as(UInt64*), count * 2)
      end
    end

    # Copies *count* references. The ranges may overlap.
    def self.copy(target : Void**, source : Void**, count : UInt64) : Nil
      copy(target.as(UInt64*), source.as(UInt64*), count)
    end

    # Atomically copies *count* elements of type `T` from *source* to *target*,
    # handling overlapping ranges in the appropriate direction.
    private def self.copy(target : Pointer(T), source : Pointer(T), count : UInt64) : Nil forall T
      if target.address <= source.address
        count.times { |i| set(target + i, Atomic::Ops.load(source + i, :monotonic, true)) }
      else
        count.times { |i| set(target + (count - 1 - i), Atomic::Ops.load(source + (count - 1 - i), :monotonic, true)) }
      end
    end

    # Copies *size* bytes that never change, at any address, to values stored as
    # *storage*.
    def self.write(target : UInt8*, source : UInt8*, size : UInt64, storage : JIT::Storage) : Nil
      case storage
      in .i8?          then target.copy_from(source, size)
      in .i16?         then write(target.as(UInt16*), source, size)
      in .b32?         then write(target.as(UInt32*), source, size)
      in .b64?, .b128? then write(target.as(UInt64*), source, size)
      end
    end

    # Copies *size* bytes from unaligned *source* into aligned atomic cells of type `T`.
    private def self.write(target : Pointer(T), source : UInt8*, size : UInt64) : Nil forall T
      (size // sizeof(T)).times do |i|
        value = uninitialized T
        pointerof(value).as(UInt8*).copy_from(source + i * sizeof(T), sizeof(T))
        set(target + i, value)
      end
    end

    # Writes *value*, one or two slots, *size* bytes in all.
    def self.fill(target : UInt8*, value : UInt64*, size : UInt64, storage : JIT::Storage) : Nil
      count = size >> storage.shift
      case storage
      in .i8?   then Slice.new(target, size).fill(value[0].to_u8!)
      in .i16?  then count.times { |i| set(target.as(UInt16*) + i, value[0].to_u16!) }
      in .b32?  then count.times { |i| set(target.as(UInt32*) + i, value[0].to_u32!) }
      in .b64?  then count.times { |i| set(target.as(UInt64*) + i, value[0]) }
      in .b128? then (count * 2).times { |i| set(target.as(UInt64*) + i, value[i & 1]) }
      end
    end

    # Stores *value* into *cell* with monotonic atomic ordering.
    private def self.set(cell : Pointer(T), value : T) : Nil forall T
      Atomic::Ops.store(cell, value, :monotonic, true)
    end
  end
end
