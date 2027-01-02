require "./memory_budget"

module Awsm::Runtime
  # :nodoc:
  #
  # Counts bytes that a store takes for one purpose.
  class Space
    @used = Atomic(UInt64).new(0_u64)

    # What is in use also counts for *budget*.
    def initialize(@budget : MemoryBudget? = nil)
    end

    # Reserves *size* bytes against *limit* and any attached `MemoryBudget`.
    protected def reserve(size : UInt64, limit : UInt64) : Bool
      return false unless take(size, limit)
      return true if (budget = @budget).nil? || budget.reserve(size)
      @used.sub(size)
      false
    end

    # Atomically adds *size* to `@used` if the result does not exceed *limit*.
    private def take(size : UInt64, limit : UInt64) : Bool
      used = @used.get
      loop do
        return false if used > limit || size > limit - used
        used, done = @used.compare_and_set(used, used + size)
        return true if done
      end
    end

    # Releases *size* bytes from this space and any attached `MemoryBudget`.
    protected def release(size : UInt64) : Nil
      @used.sub(size)
      @budget.try(&.release(size))
    end

    # Returns true if adding *size* bytes would exceed *limit*.
    protected def exceeds?(size : UInt64, limit : UInt64) : Bool
      used = @used.get
      used > limit || size > limit - used
    end

    # What one memory or table takes from a space, until it is collected.
    #
    # This is an object of its own because it refers to nothing that could refer
    # to it. The collector never frees an object with a finalizer that is part of
    # a cycle, and tables usually are.
    class Claim
      # Several threads may grow and shrink it.
      @size = Atomic(UInt64).new(0_u64)
      @closed = false

      # At most *limit* bytes of *space* may be in use after growing.
      def initialize(@space : Space, @limit : UInt64)
      end

      # A claim for what belongs to no store.
      def self.unlimited : Claim
        new(Space.new, UInt64::MAX)
      end

      # Accounts for *size* more bytes, if the limit allows it.
      def grow(size : UInt64) : Bool
        return false if @closed || !@space.reserve(size, @limit)
        @size.add(size)
        true
      end

      # Like `#grow`, but first frees what is no longer used if necessary, and
      # raises if that does not help.
      def grow!(size : UInt64) : Nil
        return if grow(size)
        GC.collect
        return if grow(size)
        raise Error::RuntimeError.new("Memories and tables of the store exceed the limit of #{@limit} bytes") if @space.exceeds?(size, @limit)
        raise Error::RuntimeError.new("The memory budget of the store is used up")
      end

      # Releases *size* bytes from this claim back to its space.
      def shrink(size : UInt64) : Nil
        return if @closed
        @size.sub(size)
        @space.release(size)
      end

      # Gives everything back for good, because its owner has ended. No other
      # thread may use this at the same time.
      def close : Nil
        return if @closed
        @closed = true
        @space.release(@size.swap(0_u64))
      end

      # Releases any remaining bytes when the claim is garbage collected.
      def finalize
        @space.release(@size.get)
      end
    end
  end
end
