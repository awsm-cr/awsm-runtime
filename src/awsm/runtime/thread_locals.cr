require "sync/rw_lock"
require "weak_ref"
require "./space"

module Awsm::Runtime
  # :nodoc:
  #
  # What the thread-local globals of a store contain, for every thread. A thread is a
  # fiber.
  #
  # The values of a thread are in one block, which only that thread reads and writes,
  # so generated code needs neither locks nor atomic instructions. The store has the
  # blocks, and fibers only know which stores have one of theirs. So neither a store
  # nor what its globals refer to outlives its use because a fiber goes on, and
  # nothing of a thread remains when its fiber ends.
  class ThreadLocals
    # Bytes that a global takes in the block of each thread.
    SIZE = sizeof(Abi::Global).to_u64

    # Bytes of a block at first.
    private INITIAL = SIZE * 4

    # What threads have that use none of these globals.
    NONE = Pointer(Abi::ThreadLocals).malloc(1)

    # The place of a global that was collected.
    private class Free
      # Byte offset of the recycled slot within each thread's block.
      getter offset : UInt64
      # Next free slot in the lock-free freelist.
      property following : Free?

      # Creates a freelist node for *offset*.
      def initialize(@offset : UInt64)
      end
    end

    # Hands out places in blocks. Refers to nothing that could refer to it, because
    # the collector never frees an object with a finalizer that is part of a cycle.
    private class Places
      # Bytes that all blocks need.
      getter size = 0_u64
      @free = Atomic(Free?).new(nil)

      # A place that no global has, and whether one had it before. Not for use by
      # several threads at once.
      def take : {UInt64, Bool}
        while first = @free.get
          _, done = @free.compare_and_set(first, first.following)
          return {first.offset, true} if done
        end
        {@size, false}.tap { @size += SIZE }
      end

      # Never locks anything, because the collector calls it at any time.
      def give_back(offset : UInt64) : Nil
        free = Free.new(offset)
        following = @free.get
        loop do
          free.following = following
          following, done = @free.compare_and_set(following, free)
          break if done
        end
      end
    end

    # The place of one global, until that is collected.
    class Place
      # Byte offset of this global within each thread's local block.
      getter offset : UInt64

      # Associates *offset* with *places* so it is recycled when finalized.
      protected def initialize(@offset : UInt64, @places : Places)
      end

      # Returns `@offset` to the freelist when the owning global is collected.
      def finalize
        @places.give_back(@offset)
      end
    end

    # The block of one thread.
    private class Block
      # Generated code keeps the address of this.
      getter cell : Abi::ThreadLocals* = Pointer(Abi::ThreadLocals).malloc(1)

      @claim : Space::Claim?

      # Makes sure that the block has *size* bytes, which *space* accounts for.
      # Returns false if that would exceed *limit*, or a memory budget.
      def grow(size : UInt64, space : Space, limit : UInt64) : Bool
        old = @cell.value.size
        return true if size <= old
        size = Math.max(size, Math.max(INITIAL, old * 2))
        # Both blocks exist for a moment.
        claim = Space::Claim.new(space, limit)
        return false unless claim.grow(size)
        # Not `Pointer.malloc`, which would not be scanned for references.
        base = GC.malloc(size).as(UInt8*)
        base.copy_from(@cell.value.base, old)
        @cell.value.base = base
        @cell.value.size = size
        @claim.try(&.close)
        @claim = claim
        true
      end

      # Zeroes the global slot at *offset* if it lies within the allocated block.
      def clear(offset : UInt64) : Nil
        (@cell.value.base + offset).clear(SIZE) if offset < @cell.value.size
      end

      # Clears the block metadata and releases its `Space::Claim`.
      def close : Nil
        @cell.value.size = 0_u64
        @cell.value.base = Pointer(UInt8).null
        @claim.try(&.close)
      end
    end

    @places = Places.new
    # By the identity of the fiber. All that exist have not ended.
    @blocks = {} of UInt64 => Block
    @lock = Sync::RWLock.new

    # *space* accounts for the blocks.
    def initialize(@space : Space)
    end

    # Finds a place for another global, which contains zero for every thread.
    def add : Place
      @lock.write do
        offset, used = @places.take
        # The owners of the blocks do not touch this place, as nothing refers to it.
        @blocks.each_value(&.clear(offset)) if used
        Place.new(offset, @places)
      end
    end

    # The block of *fiber*, or `NONE`.
    def find(fiber : Fiber) : Abi::ThreadLocals*
      @lock.read { @blocks[fiber.object_id]? }.try(&.cell) || NONE
    end

    # The block of *fiber*, which has to be the current one, with room for the global
    # at *offset*. All blocks together may have *limit* bytes along with everything
    # else in the space.
    def grow(fiber : Fiber, offset : UInt64, limit : UInt64) : Abi::ThreadLocals*
      created = false
      block = @lock.write do
        known = @blocks[fiber.object_id]?
        created = known.nil?
        known ||= @blocks[fiber.object_id] = Block.new
        known if known.grow(Math.max(offset + SIZE, @places.size), @space, limit)
      end
      fiber.awsm_remember(self) if created
      block.try(&.cell) || raise Error::Trap.new("out of memory for thread-local globals")
    end

    # Drops what belongs to *fiber*, which is about to end.
    def forget(fiber : Fiber) : Nil
      # The first fiber of a thread ends with it, so nothing could resume it. No other
      # fiber depends on that thread any more, so whoever has the lock goes on.
      until @lock.try_lock_write?
        break @lock.lock_write unless fiber == Thread.current.@main_fiber
        Thread.yield
      end
      begin
        @blocks.delete(fiber.object_id).try(&.close)
      ensure
        @lock.unlock_write
      end
    end

    # Number of threads that have a block. Only for tests.
    def size : Int32
      @lock.read { @blocks.size }
    end
  end
end

class Fiber
  # Stores with thread-local globals that this fiber has used.
  @awsm_locals : Array(WeakRef(Awsm::Runtime::ThreadLocals))?

  # :nodoc:
  # Has *locals* told when this fiber ends.
  def awsm_remember(locals : Awsm::Runtime::ThreadLocals) : Nil
    known = @awsm_locals ||= [] of WeakRef(Awsm::Runtime::ThreadLocals)
    # A fiber can work for any number of stores, one after the other.
    known.reject!(&.value.nil?) if known.size == known.@capacity
    known << WeakRef.new(locals)
  end

  # Notifies all remembered `ThreadLocals` tables that this fiber has terminated.
  protected def awsm_forget_locals : Nil
    @awsm_locals.try(&.each(&.value.try(&.forget(self))))
    @awsm_locals = nil
  end

  # :nodoc:
  # Every fiber ends up here when it ends. Until this returns it can run code and be
  # suspended, and the collector knows its stack.
  def self.inactive(fiber : Fiber)
    fiber.awsm_forget_locals
    previous_def
  end
end
