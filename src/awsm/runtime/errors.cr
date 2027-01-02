module Awsm
  # A place in a call stack: a function, by index in *module*, and the position of
  # an instruction in it. Instructions are counted from zero in the order of the
  # binary format, without `else` and `end`.
  record Runtime::StackFrame, function : UInt32, position : UInt32, module : AST::Module

  class Error::Trap
    # Calls that were active, innermost first. Host functions do not appear.
    getter frames : Array(Runtime::StackFrame) { [] of Runtime::StackFrame }

    # :nodoc:
    setter frames
  end

  # Raised when WebAssembly throws an exception that nothing catches. Raised by
  # a host function, it can be caught by the WebAssembly code that called it.
  class Runtime::WasmException < Error::RuntimeError
    # What kind of exception this is.
    getter tag : Tag
    # Values it carries.
    getter values : Array(Value)

    # *values* must match the parameters of *tag*.
    def initialize(@tag, @values)
      super("Uncaught WebAssembly exception")
    end
  end

  # Raised by a `call` whose limits do not allow it to finish.
  class Runtime::GasExhausted < Error::Trap
    # Creates an instruction-limit trap error.
    def initialize
      super("instruction limit exceeded")
    end
  end

  # Raised by calls into a store after `Store#interrupt`.
  class Runtime::Interrupted < Error::Trap
    # Creates an interruption trap error.
    def initialize
      super("interrupted")
    end
  end

  # :nodoc:
  module Runtime::Traps
    # The trap for a code, with the message the specification uses.
    def self.for(code : JIT::TrapCode) : Error::Trap
      Error::Trap.new(case code
      in .pending?                       then "unknown trap"
      in .unreachable?                   then "unreachable"
      in .memory_out_of_bounds?          then "out of bounds memory access"
      in .table_out_of_bounds?           then "out of bounds table access"
      in .undefined_element?             then "undefined element"
      in .uninitialized_element?         then "uninitialized element"
      in .indirect_call_type_mismatch?   then "indirect call type mismatch"
      in .integer_overflow?              then "integer overflow"
      in .integer_divide_by_zero?        then "integer divide by zero"
      in .invalid_conversion_to_integer? then "invalid conversion to integer"
      in .null_reference?                then "null reference"
      in .null_function_reference?       then "null function reference"
      in .null_struct_reference?         then "null structure reference"
      in .null_array_reference?          then "null array reference"
      in .null_i31_reference?            then "null i31 reference"
      in .null_exception_reference?      then "null exception reference"
      in .array_out_of_bounds?           then "out of bounds array access"
      in .cast_failure?                  then "cast failure"
      in .unaligned_atomic?              then "unaligned atomic"
      in .unshared_wait?                 then "expected shared memory"
      end)
    end

    # Creates a trap for exhausting the WebAssembly call stack.
    def self.stack_overflow : Error::Trap
      Error::Trap.new("call stack exhausted")
    end
  end
end
