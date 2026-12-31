module Awsm::Runtime
  # :nodoc:
  #
  # Memory for the frames of generated code during one call from the host, and
  # the calls that its host functions make in turn.
  #
  # Generated code may use it up to a soft limit, which grows on demand. Only
  # that part is ever touched, or scanned by the garbage collector.
  class ValueStack
    INITIAL = 32_u64 * 1024

    # Unused stacks that keep their memory.
    MAX_IDLE = 32

    # What is left of a stack from *base*.
    record Rest, stack : ValueStack, base : UInt64*

    # All stacks ever made, for the collector. It runs while other threads are
    # stopped, so this cannot be protected by a lock. For the same reason stacks
    # are never removed, but used again.
    @@all = Atomic(ValueStack?).new(nil)
    # Unused stacks with memory, the most recently used last, and without.
    @@idle = [] of ValueStack
    @@empty = [] of ValueStack
    @@lock = Sync::RWLock.new
    @following : ValueStack?

    getter size = 0_u32
    getter base = Pointer(UInt64).null
    getter limit = 0_u64
    @in_use = false

    # Yields a stack for a call that may use *size* bytes, and where to begin.
    # The first *needed* bytes can be used at once.
    #
    # Calls from host functions continue on the stack of their caller. Besides
    # saving time and memory, this keeps recursion through the host from making
    # thousands of stacks: the collector avoids addresses that anything seems to
    # refer to, and could not find room for large objects between them.
    #
    # *fiber* must be the current one.
    def self.use(size : UInt32, needed : UInt32, fiber : Fiber = Fiber.current, & : ValueStack, UInt64* -> T) : T forall T
      rest = fiber.awsm_stack
      # Whatever runs until the next host function must not use the rest too.
      fiber.awsm_stack = nil
      begin
        if rest && size <= rest.stack.size
          rest.stack.share(rest.base.address + needed) { yield rest.stack, rest.base }
        else
          stack = acquire(size)
          begin
            yield stack, stack.base
          ensure
            stack.release
          end
        end
      ensure
        fiber.awsm_stack = rest
      end
    end

    # Lets all calls that the block makes one after the other share a stack, unless they
    # do already. Taking one for each means waiting for other threads that do the same.
    def self.hold(size : UInt32, fiber : Fiber = Fiber.current, & : -> T) : T forall T
      rest = fiber.awsm_stack
      return yield if rest && size <= rest.stack.size
      stack = acquire(size)
      fiber.awsm_stack = Rest.new(stack, stack.base)
      begin
        yield
      ensure
        fiber.awsm_stack = rest
        stack.release
      end
    end

    private def self.acquire(size : UInt32) : ValueStack
      stack = @@lock.write do
        if index = @@idle.rindex { |idle| idle.size == size }
          @@idle.delete_at(index)
        else
          @@empty.pop?
        end
      end
      stack ||= new
      stack.prepare(size)
      stack
    end

    protected def release : Nil
      @in_use = false
      @@lock.write do
        @@idle << self
        if @@idle.size > MAX_IDLE
          oldest = @@idle.shift
          oldest.discard
          @@empty << oldest
        end
      end
    end

    private def initialize
      following = @@all.get
      loop do
        @following = following
        following, done = @@all.compare_and_set(following, self)
        break if done
      end
    end

    protected def prepare(size : UInt32) : Nil
      if @base.null?
        # Large blocks come from the system and use memory when touched.
        @base = LibC.malloc(size).as(UInt64*)
        if @base.null?
          @@lock.write { @@empty << self }
          raise Error::RuntimeError.new("Not enough memory for a stack")
        end
        @size = size
      end
      @limit = @base.address + Math.min(INITIAL, @size.to_u64)
      @in_use = true
    end

    protected def discard : Nil
      LibC.free(@base.as(Void*))
      @base = Pointer(UInt64).null
    end

    # Yields while a nested call uses the stack, which needs it to *address*.
    protected def share(address : UInt64, &)
      limit = @limit
      raise Traps.stack_overflow if address > limit && !grow(address)
      begin
        yield
      ensure
        @limit = limit
      end
    end

    # Stacks with memory, used or not. Only for tests.
    def self.count : Int32
      count = 0
      stack = @@all.get
      while stack
        count += 1 unless stack.base.null?
        stack = stack.following
      end
      count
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
