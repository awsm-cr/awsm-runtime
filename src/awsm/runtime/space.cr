module Awsm::Runtime
  # :nodoc:
  #
  # Counts the bytes that the memories and tables of a store take.
  class Space
    @used = Atomic(UInt64).new(0_u64)

    protected def reserve(size : UInt64, limit : UInt64) : Bool
      used = @used.get
      loop do
        return false if used > limit || size > limit - used
        used, done = @used.compare_and_set(used, used + size)
        return true if done
      end
    end

    protected def release(size : UInt64) : Nil
      @used.sub(size)
    end

    # What one memory or table takes from a space, until it is collected.
    #
    # This is an object of its own because it refers to nothing that could refer
    # to it. The collector never frees an object with a finalizer that is part of
    # a cycle, and tables usually are.
    class Claim
      @size = 0_u64

      # At most *limit* bytes of *space* may be in use after growing.
      def initialize(@space : Space, @limit : UInt64)
      end

      # A claim for what belongs to no store.
      def self.unlimited : Claim
        new(Space.new, UInt64::MAX)
      end

      # Accounts for *size* more bytes, if the limit allows it.
      def grow(size : UInt64) : Bool
        return false unless @space.reserve(size, @limit)
        @size += size
        true
      end

      # Like `#grow`, but first frees what is no longer used if necessary, and
      # raises if that does not help.
      def grow!(size : UInt64) : Nil
        return if grow(size)
        GC.collect
        return if grow(size)
        raise Error::RuntimeError.new("Memories and tables of the store exceed the limit of #{@limit} bytes")
      end

      def shrink(size : UInt64) : Nil
        @size -= size
        @space.release(size)
      end

      def finalize
        @space.release(@size)
      end
    end
  end
end
