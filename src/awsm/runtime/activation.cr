require "./value_stack"

module Awsm::Runtime
  # :nodoc:
  #
  # Instructions left for a call from the host, shared with the calls that it
  # makes through host functions, and with threads that it starts. Each of these
  # may do as much as one `Activation::SLICE` before it notices that others have
  # used up everything.
  class Meter
    # Creates a meter initialized with *limit* instruction units (clamped to `Int64::MAX`).
    def initialize(limit : UInt64)
      @remaining = Atomic(Int64).new(Math.min(limit, Int64::MAX.to_u64).to_i64)
    end

    # Counts anew, for the next call.
    def refill(limit : UInt64) : Nil
      @remaining.set(Math.min(limit, Int64::MAX.to_u64).to_i64)
    end

    # Work left until the call has to stop. Negative if it should have.
    def remaining : Int64
      @remaining.get
    end

    # What counts for calls on this fiber, if anything does yet.
    def self.current?(fiber : Fiber = Fiber.current) : Meter?
      fiber.awsm_meter
    end

    # Yields while *meter* counts for calls on this fiber. Lets work continue on
    # other fibers without getting more of it.
    def self.use(meter : Meter?, fiber : Fiber = Fiber.current, & : -> T) : T forall T
      previous = fiber.awsm_meter
      fiber.awsm_meter = meter
      begin
        yield
      ensure
        fiber.awsm_meter = previous
      end
    end

    # Pays for work that the host does for the guest. Raises when there is none
    # left.
    def pay(amount : UInt64) : Nil
      consume(Math.min(amount, Int64::MAX.to_u64 // 2).to_i64)
      raise GasExhausted.new if empty?
    end

    # Work that may be done before asking again.
    def grant : Int64
      Math.min(remaining, Activation::SLICE)
    end

    # Atomically deducts *amount* units from the remaining budget, saturating against underflow.
    def consume(amount : Int64) : Nil
      left = remaining
      loop do
        left, done = @remaining.compare_and_set(left, Math.max(left, Int64::MIN // 2) - amount)
        return if done
      end
    end

    # Returns true once the instruction budget has been exhausted.
    def empty? : Bool
      remaining < 0
    end
  end

  # :nodoc:
  #
  # One call from the host into generated code.
  class Activation
    # Units of work between chances for other fibers to run.
    SLICE = 200_000_i64

    # How much of something takes about as long as an instruction.
    enum WorkUnit : UInt64
      Bytes      = 64
      References =  8
    end

    # Handlers that can be looked at in the time of an instruction.
    private HANDLERS_PER_UNIT = 16

    # Native stack left for helpers and host functions.
    private RESERVED = 512_u64 * 1024

    # Pointer to the JIT ABI execution context passed into generated code.
    getter context : Abi::Context*
    # Why generated code was abandoned.
    property error : ::Exception?
    # WebAssembly stack frames collected while unwinding a trap.
    property frames = [] of StackFrame
    @granted = 0_i64
    # Highest address a value frame may ever reach.
    @maximum : UInt64

    # Invokes *function* with *args* under *limits*, synchronizing on the store unless shared.
    def self.call(function : Function, args : Array(Value), limits : ExecutionLimits) : Array(Value)
      # Shared functions only use what any number of threads can use at once.
      return run(function, args, limits) if function.shared?
      function.store.synchronize { run(function, args, limits) }
    end

    # Marshals *args* onto a `ValueStack`, runs *function*, and decodes its results.
    private def self.run(function : Function, args : Array(Value), limits : ExecutionLimits) : Array(Value)
      raise Interrupted.new if function.store.interrupted?
      type = function.type
      needed = minimum_stack(type)
      size = Math.max(limits.max_stack_size, needed)
      ValueStack.use(size, needed) do |stack, base|
        Slots.write_all(base, args, type.params, function.types, function.store.infos)
        metered(limits) { |meter| new(stack, base, size, limits, meter, function.store).run(function.pointer) }
        Slots.read_all(base, type.results, function.types)
      end
    end

    # :nodoc:
    # Yields the stack for a call of *function*, where it begins and what the call
    # may use of it. For `PreparedCall`.
    def self.enter(function : Function, fiber : Fiber, & : ValueStack, UInt64*, UInt32 ->) : Nil
      unless function.shared?
        return function.store.synchronize(fiber) { on_stack(function, fiber) { |stack, base, size| yield stack, base, size } }
      end
      on_stack(function, fiber) { |stack, base, size| yield stack, base, size }
    end

    # Checks for store interruption and acquires a `ValueStack` for calling *function*.
    private def self.on_stack(function : Function, fiber : Fiber, & : ValueStack, UInt64*, UInt32 ->) : Nil
      raise Interrupted.new if function.store.interrupted?
      needed = minimum_stack(function.type)
      size = Math.max(function.limits.max_stack_size, needed)
      ValueStack.use(size, needed, fiber) { |stack, base| yield stack, base, size }
    end

    # :nodoc:
    # Calls *function* with the arguments at *base*, in *activation* if there is one
    # to use again. Returns the activation, which is free then.
    def self.perform(activation : Activation?, function : Function, stack : ValueStack, base : UInt64*, size : UInt32, fiber : Fiber) : Activation
      limits = function.limits
      metered(limits, fiber) do |meter|
        if activation
          activation.prepare(stack, base, size, meter, fiber)
        else
          activation = new(stack, base, size, limits, meter, function.store)
        end
        activation.run(function.pointer)
      end
      activation.not_nil!
    end

    # Yields the meter of the call this one is nested in, or a new one.
    private def self.metered(limits : ExecutionLimits, fiber : Fiber = Fiber.current, &) : Nil
      if meter = fiber.awsm_meter
        yield meter
      elsif limit = limits.max_instructions
        fiber.awsm_meter = meter = Meter.new(limit)
        begin
          yield meter
        ensure
          fiber.awsm_meter = nil
        end
      else
        yield nil
      end
    end

    # Returns the minimum stack bytes required to hold the arguments or results of *type*.
    private def self.minimum_stack(type : Types::FuncType) : UInt32
      (Math.max(JIT::Layout.size(type.params), JIT::Layout.size(type.results)) * 8).to_u32
    end

    # Runs code that takes no arguments and leaves one word, in *instance*.
    #
    # The caller must be running in the store.
    def self.evaluate(code : Void*, instance : Abi::Instance*, & : UInt64* -> T) : T forall T
      limits = ExecutionLimits.default
      size = limits.max_stack_size
      ValueStack.use(size, 0_u32) do |stack, base|
        new(stack, base, size, limits, nil, nil).run(code, instance, Pointer(Abi::Function).null)
        yield base
      end
    end

    # Allocates an `Abi::Context` and prepares this activation for its first call.
    protected def initialize(@stack : ValueStack, @base : UInt64*, size : UInt32, @limits : ExecutionLimits, @meter : Meter?, @store : Store?)
      @context = Pointer(Abi::Context).malloc(1)
      @context.value.table = Helpers.table
      @context.value.owner = Pointer(Void).new(object_id)
      @maximum = 0_u64
      prepare(@stack, @base, size, @meter)
    end

    # Makes this ready for a call. An earlier one must have returned normally.
    protected def prepare(@stack : ValueStack, @base : UInt64*, size : UInt32, @meter : Meter?, fiber : Fiber = Fiber.current) : Nil
      @maximum = @base.address + Math.min(usable_stack(fiber), size.to_u64)
      @context.value.stack_limit = Math.min(@stack.limit, @maximum)
      @context.value.thread_locals = @store.try(&.thread_locals?).try(&.find(fiber)) || ThreadLocals::NONE
    end

    # Enters JIT code for *function* using its entry point and instance pointer.
    protected def run(function : Abi::Function*) : Nil
      run(function.value.code, function.value.instance, function)
    end

    # Invokes the JIT entry stub for *code* in *instance*, settling gas and raising on abnormal exit.
    protected def run(code : Void*, instance : Abi::Instance*, function : Abi::Function*) : Nil
      grant
      enter = JIT::Stubs::Enter.new(JIT::Stubs.address(JIT::Stub::Enter), Pointer(Void).null)
      status = enter.call(@context, code, @base, instance, function)
      settle
      raise_error if status != 0
    end

    # Reconstructs and raises the pending Crystal exception or uncaught `WasmException`, attaching trap frames.
    private def raise_error : NoReturn
      exception = @context.value.exception
      error = @error || Exceptions.error(exception.as(Abi::ExceptionObject*))
      error.frames.concat(@frames) if error.is_a?(Error::Trap)
      raise error
    end

    # Bytes of value stack that cannot exhaust the native stack. Because of
    # `JIT::Lowering::MIN_FRAME`, a call never uses more than three times as
    # much of the native stack.
    private def usable_stack(fiber : Fiber) : UInt64
      available = NativeStack.left(fiber)
      raise Traps.stack_overflow if available < RESERVED * 2
      (available - RESERVED) // 3
    end

    # Handles a frame that ends at *address*, beyond the limit.
    def grow_stack(address : UInt64) : Bool
      return false if address > @maximum || !@stack.grow(address)
      @context.value.stack_limit = Math.min(@stack.limit, @maximum)
      true
    end

    # Lets calls that the block makes continue on this stack, from *address*.
    def lend_stack(address : UInt64, &) : Nil
      fiber = Fiber.current
      fiber.awsm_stack = ValueStack::Rest.new(@stack, Pointer(UInt64).new(address))
      begin
        yield
      ensure
        fiber.awsm_stack = nil
      end
    end

    # Accounts for the work done since the last `grant`.
    def settle : Nil
      @meter.try(&.consume(@granted - @context.value.quantum))
      @granted = @context.value.quantum
    end

    # Grants the next instruction quantum from `@meter` (or `SLICE` when unmetered) to `@context`.
    def grant : Nil
      @granted = @meter.try(&.grant) || SLICE
      @context.value.quantum = @granted
    end

    # Pays for work whose amount only shows at run time, after it succeeded, so
    # that failures are reported as what they are. Small amounts are free, as
    # they are included in the instruction.
    def charge(amount : UInt64, unit : WorkUnit) : Nil
      work = amount // unit.value
      return if work == 0
      spend(work.to_i64)
      yield_fiber if @context.value.quantum < 0
    end

    # `quantum -= work` would change a copy of the context.
    private def spend(work : Int64) : Nil
      @context.value.quantum = @context.value.quantum - work
    end

    # Called when the quantum is used up.
    def yield_fiber : Nil
      settle
      raise GasExhausted.new if @meter.try(&.empty?)
      Fiber.yield
      raise Interrupted.new if @store.try(&.interrupted?)
      grant
    end

    # Blocks the fiber until *address* of *waiters* is notified, or for *timeout*
    # nanoseconds unless that is negative. Returns the result of the instruction.
    #
    # The block tells whether to wait at all, which no notification can overtake.
    #
    # With a limit on instructions, waiting costs one per nanosecond, roughly
    # what a loop would have used in that time. So every wait ends.
    def wait(waiters : Waiters, address : UInt64, timeout : Int64, & : -> Bool) : UInt64
      store = @store || raise "BUG: wait in a constant expression"
      settle
      budget = @meter.try(&.remaining)
      raise GasExhausted.new if budget && budget < 0
      limited = !budget.nil? && (timeout < 0 || timeout > budget)
      longest = limited ? budget : (timeout if timeout >= 0)
      started = Time.instant
      outcome = waiters.wait(address, longest.try(&.nanoseconds), store.interruption) { yield }
      raise Interrupted.new if store.interrupted?
      if budget
        @meter.try(&.consume(Math.min((Time.instant - started).total_nanoseconds, budget.to_f).to_i64))
        raise GasExhausted.new if limited && outcome.timed_out?
      end
      grant
      outcome.value.to_u64
    end

    # Records *error* as the reason for unwinding. An exception that
    # WebAssembly can catch becomes its own.
    def fail(error : ::Exception) : Nil
      @error = error
      @context.value.exception = Pointer(Void).null
      return unless error.is_a?(WasmException)
      @context.value.exception = Exceptions.allocate(error, @limits.max_object_memory).as(Void*)
    rescue failure
      # The exception could not be created, for example because the host gave it
      # values that its tag does not have.
      @error = failure
    end

    # Records an exception thrown by WebAssembly.
    def throw(exception : Abi::ExceptionObject*) : Nil
      @error = nil
      @context.value.exception = exception.as(Void*)
    end

    # Finds the handler for the pending exception, or abandons the activation
    # and returns false. *pc* is in the function whose frame is *frame*, and
    # *position* is where the function was, unless *pc* tells.
    def unwind(position : UInt32?, pc : UInt64, frame : UInt64*) : Bool
      catchable = !@context.value.exception.null?
      until frame.as(Void*) == @context.value.entry_sp
        spend(1_i64)
        if location = JIT::ModuleCode.find(pc)
          spend((location.function.handlers.size // HANDLERS_PER_UNIT).to_i64)
          at = position || location.position
          if catchable && (handler = location.handler(at))
            @context.value.resume_frame = frame.as(Void*)
            @context.value.resume_code = handler
            @error = nil
            @frames.clear
            return true
          end
          @frames << StackFrame.new(location.function.index, at, location.module)
        end
        position = nil
        pc = frame[1]
        frame = Pointer(UInt64).new(frame[0])
      end
      false
    end
  end
end

class Fiber
  # :nodoc:
  # Instruction budget of the WebAssembly call this fiber is in.
  property awsm_meter : Awsm::Runtime::Meter?
  # :nodoc:
  # Stack for WebAssembly calls made by the host function this fiber is in.
  property awsm_stack : Awsm::Runtime::ValueStack::Rest?
end
