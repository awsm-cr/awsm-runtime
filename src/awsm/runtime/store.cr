require "sync/rw_lock"
require "./type_info"
require "./object_memory"
require "./space"

module Awsm::Runtime
  # Everything that a group of instances may share. References and functions can
  # only be passed between instances of the same store.
  class Store
    # :nodoc:
    getter registry = Types::TypeRegistry.new
    # :nodoc:
    getter infos = TypeInfos.new
    # :nodoc:
    getter object_memory : ObjectMemory
    # :nodoc:
    getter space = Space.new
    # :nodoc:
    # Instance that host functions belong to.
    getter host_instance : Abi::Instance*

    # :nodoc:
    # Closed by `#interrupt`, which wakes everyone who receives from it.
    getter interruption = Channel(Nil).new

    @interrupted = Atomic(Bool).new(false)

    def initialize
      @object_memory = ObjectMemory.new(@infos)
      # Generated code loads the bounds of the first memory of whatever
      # instance it enters, so there must be one.
      @host_instance = Pointer(Abi::Instance).malloc(1)
      @host_instance.value.memory0 = Pointer(Abi::Memory).malloc(1)
    end

    # Stops WebAssembly in this store for good: running and later calls raise
    # `Interrupted`. Can be called from any fiber or thread.
    #
    # Running code notices when it lets other fibers run, which it does regularly,
    # and code in `memory.atomic.wait32` or `wait64` notices at once.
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
      @interruption.close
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
      pointer = Pointer(Abi::Function).new(reference.low_bits)
      if pointer.value.host.null?
        pointer.value.instance.value.owner.as(ModuleInstance).function(pointer.value.index)
      else
        host = pointer.value.host.as(HostFunction)
        Function.new(self, pointer, host.type, host.types[0], host.types, ExecutionLimits.default)
      end
    end
  end
end
