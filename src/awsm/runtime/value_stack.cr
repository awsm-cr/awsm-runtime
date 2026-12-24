module Awsm::Runtime
  # :nodoc:
  #
  # Memory for the frames of generated code during one call from the host.
  #
  # Generated code may use it up to a soft limit, which grows on demand. Only
  # that part is ever touched, or scanned by the garbage collector.
  class ValueStack
    INITIAL = 32_u64 * 1024

    # All stacks ever made, for the collector. It runs while other threads are
    # stopped, so this cannot be protected by a lock.
    @@all = Atomic(ValueStack?).new(nil)
    @@free = {} of UInt32 => Array(ValueStack)
    @@lock = Sync::RWLock.new
    @following : ValueStack?

    getter base : UInt64*
    getter limit = 0_u64
    @in_use = false

    # Takes an unused stack of *size* bytes.
    def self.acquire(size : UInt32) : ValueStack
      stack = @@lock.write { @@free[size]?.try(&.pop?) } || new(size)
      stack.reset
      stack
    end

    # Returns a stack that is not used any more.
    def release : Nil
      @in_use = false
      @@lock.write { (@@free[@size] ||= [] of ValueStack) << self }
    end

    private def initialize(@size : UInt32)
      # Large blocks come from the system and use memory when touched.
      @base = LibC.malloc(@size).as(UInt64*)
      raise Error::RuntimeError.new("Not enough memory for a stack") if @base.null?
      following = @@all.get
      loop do
        @following = following
        following, done = @@all.compare_and_set(following, self)
        break if done
      end
    end

    protected def reset : Nil
      @limit = @base.address + Math.min(INITIAL, @size.to_u64)
      @in_use = true
    end

    # Raises the soft limit to *address*, or returns false if the stack is not
    # that large.
    def grow(address : UInt64) : Bool
      return false if address > @base.address + @size
      used = Math.max(address - @base.address, (@limit - @base.address) * 2)
      @limit = @base.address + Math.min(used, @size.to_u64)
      true
    end

    protected def self.push_roots : Nil
      stack = @@all.get
      while stack
        stack.push_roots
        stack = stack.following
      end
    end

    protected getter following

    protected def push_roots : Nil
      GC.push_stack(@base.as(Void*), Pointer(Void).new(@limit)) if @in_use
    end

    {% unless flag?(:gc_none) %}
      # `GC.before_collect` only supports a single caller, which is the
      # standard library.
      @@previous : Proc(Void) = LibGC.get_push_other_roots
      LibGC.set_push_other_roots -> do
        ValueStack.push_roots
        @@previous.call
      end
    {% end %}
  end
end
