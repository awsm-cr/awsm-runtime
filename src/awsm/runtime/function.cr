module Awsm::Runtime
  # What a host function knows about its caller.
  struct Caller
    # Instance that made the call. Nil if the host did.
    getter instance : ModuleInstance?

    # :nodoc:
    # Creates caller context for the given calling *instance* (or nil for host calls).
    def initialize(@instance : ModuleInstance?)
    end

    # Exported memory of the calling instance.
    def memory?(name : String = "memory") : Memory?
      @instance.try(&.export?(name)).as?(Memory)
    end
  end

  # A function of an instance or of the host.
  #
  # ```
  # double = Awsm::Runtime::Function.new(store, type) { |_, args| [Awsm::Value.i32(args[0].as_i32 * 2)] }
  # double.call([Awsm::Value.i32(21)]) # => [i32(42)]
  # ```
  #
  # A *shared* function, of the shared-everything-threads proposal, only uses what
  # is shared as well. Any number of threads can run shared functions of the same
  # store at the same time, also next to one that runs other functions. That
  # includes the block of one that the host creates, which must be prepared for it.
  class Function
    # Signature, whose type indices belong to the module that defines it.
    getter type : Types::FuncType
    # :nodoc:
    # Pointer to the JIT ABI function descriptor.
    getter pointer : Abi::Function*
    # :nodoc:
    # Canonicalized function type in the store's type registry.
    getter canonical : Types::CanonicalType
    # :nodoc:
    # Resolved types of the defining module or host signature.
    getter types : Types::ResolvedTypes
    # :nodoc:
    # Store that owns this function.
    getter store : Store
    # :nodoc:
    # Execution limits applied when calling this function from the host.
    getter limits : ExecutionLimits

    # Creates a function of the host for the instances of *store*. Raises
    # `Error::ValidationError` if it is *shared* but has parameters or results
    # that are not.
    def self.new(store : Store, type : Types::FuncType, *, shared : Bool = false, &callback : Caller, Array(Value) -> Array(Value)) : Function
      new(store, store.registry.resolve(Types::TypeSection.new << Types::SubType.new(type, shared: shared)), 0, &callback)
    end

    # :nodoc:
    # Creates a function of the host with the type at *index* of *types*, which the
    # registry of *store* has resolved.
    def self.new(store : Store, types : Types::ResolvedTypes, index : Int32, &callback : Caller, Array(Value) -> Array(Value)) : Function
      type = types.section.func_type(index.to_u32)
      define(store, types, index, HostFunction.new(type, types[index], types, store, callback))
    end

    # :nodoc:
    # Creates a function of the host that allocates no memory when it is called, the
    # counterpart of `PreparedCall`. The block gets the slots with the arguments, and
    # leaves the results there. Both are raw bits, which are not checked. Of an `i32`
    # or `f32`, only the lower half of the slot counts.
    #
    # Raises `Error::TypeMismatch` if a parameter or result is a reference.
    def self.prepared(store : Store, type : Types::FuncType, &block : UInt64* ->) : Function
      Slots.check_numbers(type)
      types = store.registry.resolve(Types::TypeSection.new << Types::SubType.new(type))
      define(store, types, 0, HostFunction.new(type, types[0], types, store, block))
    end

    # Allocates an `Abi::Function` stub wired to *host* and wraps it in a `Function`.
    private def self.define(store : Store, types : Types::ResolvedTypes, index : Int32, host : HostFunction) : Function
      pointer = Pointer(Abi::Function).malloc(1)
      pointer.value.type = store.infos[types[index]]
      pointer.value.code = JIT::Stubs.address(JIT::Stub::HostEntry)
      pointer.value.instance = store.host_instance
      pointer.value.host = host.as(Void*)
      Cells.publish
      new(store, pointer, host.type, types[index], types, ExecutionLimits.default)
    end

    # Whether several threads can run the function at the same time.
    def shared? : Bool
      @canonical.shared?
    end

    # :nodoc:
    # Wraps an existing ABI function descriptor belonging to *store*.
    def initialize(@store, @pointer, @type, @canonical, @types, @limits : ExecutionLimits)
    end

    # Calls the function. Raises `Error::Trap` if it traps, `WasmException` if
    # it throws, and whatever host functions raise.
    def call(args : Array(Value) = [] of Value) : Array(Value)
      Activation.call(self, args, @limits)
    end

    # The function as a reference, to store in a table or pass as argument.
    def to_value : Value
      Value.reference(Value::Kind::FuncRef, @pointer.address)
    end

    # Whether both are the same function.
    def ==(other : Function) : Bool
      @pointer == other.pointer
    end

    def_hash @pointer
  end

  # :nodoc:
  # Backing host callback and signature metadata for a host-defined `Function`.
  class HostFunction
    # Signature of the host function.
    getter type : Types::FuncType
    # Canonicalized function type in the store's registry.
    getter canonical : Types::CanonicalType
    # Resolved types for the host function's signature.
    getter types : Types::ResolvedTypes
    # Store that owns this host function.
    getter store : Store
    # Slots that a call needs.
    getter frame_size : Int32

    # *callback* works on values, or on the slots themselves.
    def initialize(@type, @canonical : Types::CanonicalType, @types, @store, @callback : (Caller, Array(Value) -> Array(Value)) | (UInt64* ->))
      @frame_size = Math.max(JIT::Layout.size(@type.params), JIT::Layout.size(@type.results))
    end

    # Whether several threads may call it at the same time.
    def shared? : Bool
      @canonical.shared?
    end

    # Calls the host with arguments from *slots* and writes the results there.
    def call(caller : Caller, slots : UInt64*) : Nil
      callback = @callback
      return callback.call(slots) if callback.is_a?(UInt64* ->)
      results = callback.call(caller, Slots.read_all(slots, @type.params, @types))
      Slots.write_all(slots, results, @type.results, @types, @store.infos)
    rescue error : WasmException
      raise error if error.tag.shared? || !shared?
      # Other shared functions could catch it, and pass it to other threads.
      raise Error::RuntimeError.new("A shared function can only throw exceptions with a shared tag", cause: error)
    end
  end
end
