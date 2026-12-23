# Core WebAssembly runtime stack structures for operand values and structured control flow.
#
# ```
# stack = Awsm::Runtime::OperandStack.new
# stack.push(Awsm::Value.i32(42))
# stack.pop_i32 # => 42
# ```
module Awsm::Runtime
  # Dynamically growing operand stack for WebAssembly instruction execution.
  #
  # Stores intermediate `Value` operands in a contiguous heap buffer up to a
  # configurable maximum height, raising `Error::StackOverflow` or
  # `Error::StackUnderflow` when bounds are violated.
  #
  # ```
  # stack = Awsm::Runtime::OperandStack.new(max_size: 1024)
  # stack.push(Awsm::Value.i32(10))
  # stack.push(Awsm::Value.i32(20))
  # stack.pop_i32 + stack.pop_i32 # => 30
  # ```
  # :nodoc:
  class OperandStack
    @buffer : Pointer(Value)
    @capacity : Int32
    @sp : Int32
    @max_size : Int32

    # Creates a new empty operand stack.
    #
    # Parameters:
    # - `max_size`: Maximum number of values allowed on the stack (defaults to `65536`)
    def initialize(max_size : Int32 = 65536)
      @max_size = max_size
      @capacity = Math.min(256, max_size)
      @buffer = Pointer(Value).malloc(@capacity)
      @sp = 0
    end

    # Pushes a `Value` onto the top of the operand stack.
    #
    # Parameters:
    # - `value`: The runtime value to push
    #
    # Raises `Error::StackOverflow` if the stack has reached `max_size`.
    @[AlwaysInline]
    def push(value : Value) : Nil
      if @sp >= @capacity
        grow!
      end
      @buffer[@sp] = value
      @sp += 1
    end

    private def grow! : Nil
      raise Error::StackOverflow.new if @sp >= @max_size
      new_cap = Math.min(@capacity * 2, @max_size)
      @buffer = @buffer.realloc(new_cap)
      @capacity = new_cap
    end

    # Pops and returns the top `Value` from the operand stack.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    @[AlwaysInline]
    def pop : Value
      raise Error::StackUnderflow.new if @sp == 0
      @sp -= 1
      @buffer[@sp]
    end

    # Pops the top value and extracts it as an `Int32`.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not an `i32`.
    @[AlwaysInline]
    def pop_i32 : Int32
      pop.as_i32
    end

    # Pops the top value and extracts it as an `Int64`.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not an `i64`.
    @[AlwaysInline]
    def pop_i64 : Int64
      pop.as_i64
    end

    # Pops the top value and extracts it as a `Float32`.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not an `f32`.
    @[AlwaysInline]
    def pop_f32 : Float32
      pop.as_f32
    end

    # Pops the top value and extracts it as a `Float64`.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not an `f64`.
    @[AlwaysInline]
    def pop_f64 : Float64
      pop.as_f64
    end

    # Pops the top value and extracts it as a 128-bit `V128` SIMD vector.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not a `v128`.
    @[AlwaysInline]
    def pop_v128 : V128
      pop.as_v128
    end

    # Pops the top value and extracts it as a nullable function reference (`UInt32?`).
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not a `funcref`.
    @[AlwaysInline]
    def pop_func_ref : UInt32?
      pop.as_func_ref
    end

    # Pops the top value and extracts it as a nullable external reference (`UInt32?`).
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    # Raises `Error::TypeMismatch` if the value is not an `externref`.
    @[AlwaysInline]
    def pop_extern_ref : UInt32?
      pop.as_extern_ref
    end

    # Returns the top `Value` without removing it from the stack.
    #
    # Raises `Error::StackUnderflow` if the stack is empty.
    @[AlwaysInline]
    def peek : Value
      raise Error::StackUnderflow.new if @sp == 0
      @buffer[@sp - 1]
    end

    # Returns the current number of values on the stack.
    @[AlwaysInline]
    def size : Int32
      @sp
    end

    # Returns `true` if the stack contains no values.
    @[AlwaysInline]
    def empty? : Bool
      @sp == 0
    end

    # Removes all values from the stack by resetting the stack pointer to zero.
    @[AlwaysInline]
    def clear : Nil
      @sp = 0
    end

    # Truncates the stack down to `new_size` elements if the current height is greater.
    #
    # Parameters:
    # - `new_size`: Target stack height
    @[AlwaysInline]
    def truncate(new_size : Int32) : Nil
      @sp = new_size if new_size < @sp
    end

    # Returns the `Value` at the specified `depth` from the top of the stack (`0` = top).
    #
    # Parameters:
    # - `depth`: Zero-based offset from the top of the stack
    #
    # Raises `Error::StackUnderflow` if `depth` is negative or greater than or equal to `size`.
    @[AlwaysInline]
    def at(depth : Int32) : Value
      raise Error::StackUnderflow.new if depth >= @sp || depth < 0
      @buffer[@sp - 1 - depth]
    end

    # Drops `n` values from the top of the stack.
    #
    # Parameters:
    # - `n`: Number of values to discard
    #
    # Raises `Error::StackUnderflow` if `n` exceeds the current stack height.
    @[AlwaysInline]
    def drop(n : Int32) : Nil
      raise Error::StackUnderflow.new if n > @sp
      @sp -= n
    end

    # Returns the raw backing buffer pointer for low-level internal access.
    @[AlwaysInline]
    # :nodoc:
    def unsafe_buffer : Pointer(Value)
      @buffer
    end
  end

  # Control frame metadata for tracking structured WebAssembly control blocks during execution.
  #
  # Each `ControlFrame` records the block kind, result arity, operand stack height on entry,
  # continuation PC, and optional `else` branch PC.
  #
  # ```
  # frame = Awsm::Runtime::ControlFrame.new(
  #   kind: Awsm::Runtime::ControlFrame::Kind::Block,
  #   arity: 1,
  #   stack_height: 0,
  #   continuation: 5
  # )
  # frame.loop? # => false
  # ```
  # :nodoc:
  struct ControlFrame
    # Discriminant identifying the structured WebAssembly control construct.
    #
    # ```
    # kind = Awsm::Runtime::ControlFrame::Kind::Loop
    # kind.loop? # => true
    # ```
    enum Kind
      Block
      Loop
      If
      Function
    end

    # The kind of control block (`Block`, `Loop`, `If`, or `Function`).
    getter kind : Kind

    # Number of result values expected when branching to or exiting this frame.
    getter arity : Int32 # Number of return values

    # Height of the operand stack when this control frame was entered.
    getter stack_height : Int32 # Height of value stack when entered

    # Instruction index (PC) to resume at upon normal exit.
    getter continuation : Int32 # PC to jump to on normal exit

    # Optional instruction index (PC) of the `else` branch for `If` frames.
    getter else_pc : Int32? # PC of else branch (for if blocks)

    # Creates a new control frame.
    #
    # Parameters:
    # - `kind`: The `Kind` of control construct
    # - `arity`: Number of values yielded by this block or carried across a branch
    # - `stack_height`: Operand stack height upon entering the frame
    # - `continuation`: Continuation PC on normal exit
    # - `else_pc`: Optional PC of the `else` branch (used for `Kind::If`)
    def initialize(@kind : Kind, @arity : Int32, @stack_height : Int32,
                   @continuation : Int32, @else_pc : Int32? = nil)
    end

    # Returns `true` if this control frame represents a `loop` block.
    def loop? : Bool
      @kind.loop?
    end

    # Returns `true` if this control frame represents an `if` block.
    def if? : Bool
      @kind.if?
    end

    # Returns `true` if this control frame represents a top-level function frame.
    def function? : Bool
      @kind.function?
    end
  end

  # Stack of active `ControlFrame`s tracking structured block nesting during execution.
  #
  # ```
  # cstack = Awsm::Runtime::ControlStack.new
  # cstack.push(Awsm::Runtime::ControlFrame.new(
  #   Awsm::Runtime::ControlFrame::Kind::Function, 1, 0, 0
  # ))
  # cstack.label(0_u32).function? # => true
  # ```
  # :nodoc:
  class ControlStack
    @stack : Array(ControlFrame)
    @max_size : Int32

    # Creates a new empty control stack.
    #
    # Parameters:
    # - `max_size`: Maximum nesting depth allowed (defaults to `65536`)
    def initialize(max_size : Int32 = 65536)
      @stack = [] of ControlFrame
      @max_size = max_size
    end

    # Pushes a `ControlFrame` onto the control stack.
    #
    # Parameters:
    # - `frame`: Control frame to push
    #
    # Raises `Error::StackOverflow` if the control stack has reached `max_size`.
    def push(frame : ControlFrame) : Nil
      raise Error::StackOverflow.new if @stack.size >= @max_size
      @stack << frame
    end

    # Pops and returns the innermost `ControlFrame`.
    #
    # Raises `Error::ControlStackUnderflow` if the stack is empty.
    def pop : ControlFrame
      raise Error::ControlStackUnderflow.new if @stack.empty?
      @stack.pop
    end

    # Returns the innermost `ControlFrame` without popping it.
    #
    # Raises `Error::ControlStackUnderflow` if the stack is empty.
    def peek : ControlFrame
      raise Error::ControlStackUnderflow.new if @stack.empty?
      @stack.last
    end

    # Returns the `ControlFrame` at relative label `depth` (`0` = innermost frame).
    #
    # Parameters:
    # - `depth`: Relative label depth from the current control block
    #
    # Raises `Error::InvalidLabelDepth` if `depth` exceeds the current nesting depth.
    def label(depth : UInt32) : ControlFrame
      idx = @stack.size - 1 - depth.to_i
      raise Error::InvalidLabelDepth.new(depth) if idx < 0
      @stack[idx]
    end

    # Returns the current number of active control frames.
    def size : Int32
      @stack.size
    end

    # Returns `true` if there are no active control frames.
    def empty? : Bool
      @stack.empty?
    end

    # Removes all frames from the control stack.
    def clear : Nil
      @stack.clear
    end
  end
end
