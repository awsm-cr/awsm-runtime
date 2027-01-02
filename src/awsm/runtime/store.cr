require "sync/rw_lock"
require "./type_info"
require "./native_stack"
require "./object_memory"
require "./space"
require "./exclusion"
require "./thread_locals"
require "./wait_queues"

module Awsm::Runtime
  # Everything that a group of instances may share. References and functions can
  # only be passed between instances of the same store.
  #
  # Fibers and threads may share a store. Only one of them runs in it at a time,
  # and it lets others in whenever it waits: in a host function that sleeps or
  # reads from a socket, in `memory.atomic.wait32` and the like, or now and then while
  # WebAssembly runs. So host functions of one store never run in parallel. Use a
  # store for each thread to run several instances in parallel.
  #
  # The exception are shared functions, see `Function`: any number of threads run
  # them in the same store at the same time.
  class Store
    include Exclusion

    # :nodoc:
    # Canonical type registry shared by instances in this store.
    getter registry = Types::TypeRegistry.new
    # :nodoc:
    # Runtime ABI type descriptors for this store.
    getter infos = TypeInfos.new
    # :nodoc:
    # Tracker for garbage-collected object allocations in this store.
    getter object_memory : ObjectMemory
    # :nodoc:
    # Instance that host functions belong to.
    getter host_instance : Abi::Instance*

    # :nodoc:
    # Closed by `#interrupt`, which wakes everyone who receives from it.
    getter interruption = Channel(Nil).new

    @interrupted = Atomic(Bool).new(false)
    # Stops compiling for this store only.
    @compilation = WorkLimit.new

    # :nodoc:
    # Counts memories and tables, together with those of `#sibling`s.
    getter space : Space

    # :nodoc:
    # Optional cross-store memory budget shared with this store.
    getter memory_budget : MemoryBudget?

    @thread_locals = Atomic(ThreadLocals?).new(nil)
    @wait_queues = Atomic(WaitQueues?).new(nil)

    # :nodoc:
    # Values of thread-local globals, or nil if the store has none.
    def thread_locals? : ThreadLocals?
      @thread_locals.get(:acquire)
    end

    # :nodoc:
    # Returns the thread-local global table for this store, creating it on first access.
    def thread_locals : ThreadLocals
      if known = thread_locals?
        return known
      end
      created = ThreadLocals.new(@space)
      # Another thread may be faster.
      @thread_locals.compare_and_set(nil, created)[0] || created
    end

    # :nodoc:
    # Who waits in the managed wait queues of the store.
    def wait_queues : WaitQueues
      if known = @wait_queues.get(:acquire)
        return known
      end
      created = WaitQueues.new
      @wait_queues.compare_and_set(nil, created)[0] || created
    end

    # Creates a store that shares nothing with others.
    def self.new : Store
      new(nil)
    end

    # Creates a store whose memory also counts for *memory_budget*, which others
    # may share.
    def self.new(memory_budget : MemoryBudget?) : Store
      new(memory_budget, Space.new(memory_budget), WorkLimit.new)
    end

    # *space* and *compile_work* also count what siblings use.
    protected def initialize(@memory_budget : MemoryBudget?, @space : Space, @compile_work : WorkLimit)
      @object_memory = ObjectMemory.new(@infos, @interruption, claim?)
      # Generated code loads the bounds of the first memory of whatever
      # instance it enters, so there must be one.
      @host_instance = Pointer(Abi::Instance).malloc(1)
      @host_instance.value.memory0 = Pointer(Abi::Memory).malloc(1)
    end

    # :nodoc:
    # Accounts for memory other than memories and tables, or nil if nothing
    # limits it.
    def claim? : Space::Claim?
      @memory_budget.try { |budget| Space::Claim.new(Space.new(budget), UInt64::MAX) }
    end

    # Stops WebAssembly in this store for good: running and later calls raise
    # `Interrupted`. Can be called from any fiber or thread.
    #
    # Running code notices when it lets other fibers run, which it does regularly,
    # and code that waits for a notification notices at once. So does the
    # compiler, which may run when a function is first called.
    # Host functions are not interrupted, only the code that called them.
    #
    # ```
    # spawn do
    #   sleep 1.second
    #   store.interrupt
    # end
    # instance.call("run") # raises Interrupted after a second
    # ```
    def interrupt : Nil
      @interrupted.set(true)
      @compilation.interrupt
      @interruption.close
    end

    # A store for another thread of the same program. `ExecutionLimits#max_total_memory`
    # and `#max_compile_work` apply to all siblings together. Interrupting one does
    # not interrupt others.
    def sibling : Store
      Store.new(@memory_budget, @space, @compile_work)
    end

    # :nodoc:
    # Runs a block that compiles for an instance with *limits*. Other fibers may
    # run in the store meanwhile.
    def compile(limits : ExecutionLimits, & : -> T) : T forall T
      @compile_work.apply(limits.max_compile_work) { @compilation.apply { yield } }
    rescue error : Error::WorkInterrupted
      raise interrupted? ? Interrupted.new : error
    end

    # Whether `#interrupt` was called.
    def interrupted? : Bool
      @interrupted.get
    end

    # The function that a reference of this store refers to, or nil if it is null.
    def function(reference : Value) : Function?
      unless reference.kind.func_ref?
        raise Error::TypeMismatch.new(Value::Kind::FuncRef.to_s, reference.kind.to_s)
      end
      return if reference.null?
      raise Error::RuntimeError.new("the function belongs to another store") unless infos.include?(reference)
      function_at(reference)
    end

    # Wraps the `Abi::Function` pointed to by *reference* as a `Function`.
    private def function_at(reference : Value) : Function
      pointer = Pointer(Abi::Function).new(reference.low_bits)
      if pointer.value.host.null?
        pointer.value.instance.value.owner.as(ModuleInstance).function(pointer.value.index)
      else
        host = pointer.value.host.as(HostFunction)
        Function.new(self, pointer, host.type, host.canonical, host.types, ExecutionLimits.default)
      end
    end
  end
end
