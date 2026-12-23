module Awsm::Runtime
  # Runtime WasmGC Struct instance (allocated in Store's GC heap)
  class GcStructInstance
    getter type_idx : UInt32
    getter fields : Array(Value)

    def initialize(@type_idx : UInt32, @fields : Array(Value))
    end
  end

  # Runtime WasmGC Array instance (allocated in Store's GC heap)
  class GcArrayInstance
    getter type_idx : UInt32
    getter elements : Array(Value)

    def initialize(@type_idx : UInt32, @elements : Array(Value))
    end

    def size : UInt32
      @elements.size.to_u32
    end
  end

  # Runtime Wasm 3.0 Exception Tag instance
  class TagInstance
    getter type : Types::FuncType

    def initialize(@type : Types::FuncType)
    end
  end

  # Runtime Wasm 3.0 Exception instance (exnref payload)
  class ExnInstance
    getter tag_addr : UInt32
    getter values : Array(Value)

    def initialize(@tag_addr : UInt32, @values : Array(Value))
    end
  end

  # Crystal exception used to unwind the Wasm stack on `throw` / `throw_ref`
  class WasmThrownException < Error::Base
    getter exn_addr : UInt32

    def initialize(@exn_addr : UInt32, message : String = "uncaught wasm exception")
      super(message)
    end
  end

  # Tail call transfer signal (used inside execute_function trampoline for constant stack space)
  struct TailCallTarget
    getter func_addr : UInt32
    getter args : Array(Value)

    def initialize(@func_addr : UInt32, @args : Array(Value))
    end
  end
end
