require "sync/rw_lock"
require "./type_info"

module Awsm::Runtime
  # Everything that a group of instances may share. References and functions can
  # only be passed between instances of the same store.
  class Store
    # :nodoc:
    getter registry = Types::TypeRegistry.new
    # :nodoc:
    getter infos = TypeInfos.new
    # Instance that host functions belong to.
    #
    # :nodoc:
    getter host_instance : Abi::Instance*

    def initialize
      # Generated code loads the bounds of the first memory of whatever
      # instance it enters, so there must be one.
      @host_instance = Pointer(Abi::Instance).malloc(1)
      @host_instance.value.memory0 = Pointer(Abi::Memory).malloc(1)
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
