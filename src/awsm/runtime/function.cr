module Awsm::Runtime
  # What a host function knows about its caller.
  struct Caller
    # Instance that made the call. Nil if the host did.
    getter instance : ModuleInstance?

    # :nodoc:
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
  class Function
    # Signature, whose type indices belong to the module that defines it.
    getter type : Types::FuncType
    # :nodoc:
    getter pointer : Abi::Function*
    # :nodoc:
    getter canonical : Types::CanonicalType
    # :nodoc:
    getter types : Types::ResolvedTypes
    # :nodoc:
    getter store : Store

    # Creates a function of the host for the instances of *store*.
    def self.new(store : Store, type : Types::FuncType, &callback : Caller, Array(Value) -> Array(Value)) : Function
      types = store.registry.resolve(Types::TypeSection.new << type)
      host = HostFunction.new(type, types, store, callback)
      pointer = Pointer(Abi::Function).malloc(1)
      pointer.value.type = store.infos[types[0]]
      pointer.value.code = JIT::Stubs.address(JIT::Stub::HostEntry)
      pointer.value.instance = store.host_instance
      pointer.value.host = host.as(Void*)
      new(store, pointer, type, types[0], types, ExecutionLimits.default)
    end

    # :nodoc:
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
  class HostFunction
    getter type : Types::FuncType
    getter types : Types::ResolvedTypes
    getter store : Store

    def initialize(@type, @types, @store, @callback : Caller, Array(Value) -> Array(Value))
    end

    # Calls the host with arguments from *slots* and writes the results there.
    def call(caller : Caller, slots : UInt64*) : Nil
      results = @callback.call(caller, Slots.read_all(slots, @type.params, @types))
      Slots.write_all(slots, results, @type.results, @types, @store.infos)
    end

    # Slots that a call needs.
    getter frame_size : Int32 { Math.max(JIT::Layout.size(@type.params), JIT::Layout.size(@type.results)) }
  end
end
