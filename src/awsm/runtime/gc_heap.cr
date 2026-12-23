# Core WebAssembly runtime types including Wasm 3.0 GC heap objects, exception
# tags/instances, and tail-call transfer records.
#
# ```
# store = Awsm::Runtime::Store.new
# struct_inst = Awsm::Runtime::GcStructInstance.new(0_u32, [Awsm::Value.i32(42)])
# addr = store.add_struct(struct_inst)
# ```
module Awsm::Runtime
  # Runtime WasmGC struct instance allocated in a `Store`'s GC heap.
  #
  # Holds the defining module type index and the mutable array of field values
  # for a WebAssembly GC `struct` object.
  #
  # ```
  # inst = Awsm::Runtime::GcStructInstance.new(0_u32, [Awsm::Value.i32(10), Awsm::Value.i32(20)])
  # inst.type_idx         # => 0_u32
  # inst.fields[0].as_i32 # => 10
  # ```
  class GcStructInstance
    # The module-level type index describing this struct's layout.
    getter type_idx : UInt32

    # The runtime field values of this struct instance.
    getter fields : Array(Value)

    # Creates a new WasmGC struct instance.
    #
    # Parameters:
    # - `type_idx`: Module type index for the struct definition
    # - `fields`: Initial values for each struct field in declaration order
    def initialize(@type_idx : UInt32, @fields : Array(Value))
    end
  end

  # Runtime WasmGC array instance allocated in a `Store`'s GC heap.
  #
  # Stores the defining module type index and the backing array of element values
  # for a WebAssembly GC `array` object.
  #
  # ```
  # arr = Awsm::Runtime::GcArrayInstance.new(1_u32, [Awsm::Value.i32(1), Awsm::Value.i32(2)])
  # arr.size               # => 2_u32
  # arr.elements[1].as_i32 # => 2
  # ```
  class GcArrayInstance
    # The module-level type index describing this array's element type.
    getter type_idx : UInt32

    # The runtime element values stored in this array.
    getter elements : Array(Value)

    # Creates a new WasmGC array instance.
    #
    # Parameters:
    # - `type_idx`: Module type index for the array definition
    # - `elements`: Initial element values for the array
    def initialize(@type_idx : UInt32, @elements : Array(Value))
    end

    # Returns the number of elements in this GC array as a `UInt32`.
    def size : UInt32
      @elements.size.to_u32
    end
  end

  # Runtime Wasm 3.0 exception tag instance.
  #
  # Represents a nominal exception tag allocated in a `Store`, carrying the
  # function type signature whose parameter types define the exception payload.
  #
  # ```
  # sig = Awsm::Types::FuncType.new(
  #   Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
  #   Awsm::Types::ResultType.empty
  # )
  # tag = Awsm::Runtime::TagInstance.new(sig)
  # ```
  class TagInstance
    # The function type signature whose parameter types define the tag's payload.
    getter type : Types::FuncType

    # Creates a new exception tag instance with the given payload signature.
    #
    # Parameters:
    # - `type`: Function type whose `params` describe the tag's payload values
    def initialize(@type : Types::FuncType)
    end
  end

  # Runtime Wasm 3.0 exception instance (`exnref` payload).
  #
  # Pairs the store address of the thrown `TagInstance` with the concrete
  # payload values captured when `throw` executed.
  #
  # ```
  # exn = Awsm::Runtime::ExnInstance.new(0_u32, [Awsm::Value.i32(404)])
  # exn.tag_addr         # => 0_u32
  # exn.values[0].as_i32 # => 404
  # ```
  class ExnInstance
    # Store address of the `TagInstance` associated with this exception.
    getter tag_addr : UInt32

    # Payload values carried by this exception instance.
    getter values : Array(Value)

    # Creates a new WebAssembly exception instance.
    #
    # Parameters:
    # - `tag_addr`: Store address of the tag being thrown
    # - `values`: Payload values matching the tag's parameter types
    def initialize(@tag_addr : UInt32, @values : Array(Value))
    end
  end

  # Crystal exception used to unwind the WebAssembly call stack on `throw` or `throw_ref`.
  #
  # Caught by enclosing `try_table` handlers in `Executor` or propagated to the host
  # as an uncaught WebAssembly exception if no handler matches.
  #
  # ```
  # begin
  #   raise Awsm::Runtime::WasmThrownException.new(0_u32)
  # rescue ex : Awsm::Runtime::WasmThrownException
  #   ex.exn_addr # => 0_u32
  # end
  # ```
  class WasmThrownException < Error::Base
    # Store address of the thrown `ExnInstance`.
    getter exn_addr : UInt32

    # Creates a new thrown WebAssembly exception wrapper.
    #
    # Parameters:
    # - `exn_addr`: Store address of the thrown `ExnInstance`
    # - `message`: Human-readable error message (defaults to `"uncaught wasm exception"`)
    def initialize(@exn_addr : UInt32, message : String = "uncaught wasm exception")
      super(message)
    end
  end

  # Tail-call transfer signal used by the `Executor` trampoline to execute
  # `return_call`, `return_call_indirect`, and `return_call_ref` in constant stack space.
  #
  # ```
  # target = Awsm::Runtime::TailCallTarget.new(2_u32, [Awsm::Value.i32(1)])
  # target.func_addr # => 2_u32
  # ```
  # :nodoc:
  struct TailCallTarget
    # Store address of the target function to invoke next.
    getter func_addr : UInt32

    # Arguments to pass to the tail-called target function.
    getter args : Array(Value)

    # Creates a new tail-call transfer target.
    #
    # Parameters:
    # - `func_addr`: Store address of the callee function
    # - `args`: Argument values for the callee
    def initialize(@func_addr : UInt32, @args : Array(Value))
    end
  end
end
