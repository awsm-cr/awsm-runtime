module Awsm::Runtime
  # Bounds the memory that several stores take together, such as those that answer
  # the requests of a server. The limits of each store apply as well.
  #
  # It covers memories, tables and garbage collected objects, and for components
  # also handles, threads and the values of calls, whose size is estimated. When
  # nothing is left, memories and tables do not grow, and whatever else needs
  # memory fails.
  #
  # ```
  # budget = Awsm::Runtime::MemoryBudget.new(1_u64 << 30)
  # 10.times { Awsm::Runtime::ModuleInstance.new(Awsm::Runtime::Store.new(budget), mod) }
  # budget.used # => 655360
  # ```
  #
  # Memory counts until the garbage collector frees it, which happens at the
  # latest when somebody else needs it.
  class MemoryBudget
    # Bytes that may be in use.
    getter maximum : UInt64

    @used = Atomic(UInt64).new(0_u64)
    # Bytes handed out since the last search for unused memory.
    @recent = Atomic(UInt64).new(0_u64)
    # Whether a store was given up since then.
    @retired = Atomic(Bool).new(false)

    # Creates a budget allowing up to *maximum* bytes in use across all stores
    # that share it.
    def initialize(@maximum : UInt64)
    end

    # Bytes in use, including what the collector has yet to free.
    def used : UInt64
      @used.get
    end

    # :nodoc:
    # Accounts for *size* more bytes, unless that is too much.
    def reserve(size : UInt64) : Bool
      return true if take(size)
      return false if size > @maximum || !promising?
      GC.collect
      take(size)
    end

    # :nodoc:
    # Returns *size* previously reserved bytes back to the budget.
    def release(size : UInt64) : Nil
      @used.sub(size)
    end

    # :nodoc:
    # Tells that a store is not used any more, so that its memory can be freed.
    def retire : Nil
      @retired.set(true)
    end

    # Whether collecting garbage may help. A guest that asks again and again must
    # not cause it every time.
    private def promising? : Bool
      return false unless @retired.swap(false) | (@recent.get > @maximum // 16)
      @recent.set(0_u64)
      true
    end

    # Atomically adds *size* to `@used` if it fits within `@maximum`.
    private def take(size : UInt64) : Bool
      used = @used.get
      loop do
        return false if used > @maximum || size > @maximum - used
        used, done = @used.compare_and_set(used, used + size)
        break if done
      end
      @recent.add(size)
      true
    end
  end
end
