module Awsm::Runtime
  # Operand stack for WASM execution
  # Holds runtime values during instruction execution
  class OperandStack
    @buffer : Pointer(Value)
    @capacity : Int32
    @sp : Int32
    @max_size : Int32

    def initialize(max_size : Int32 = 65536)
      @max_size = max_size
      @capacity = Math.min(256, max_size)
      @buffer = Pointer(Value).malloc(@capacity)
      @sp = 0
    end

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

    @[AlwaysInline]
    def pop : Value
      raise Error::StackUnderflow.new if @sp == 0
      @sp -= 1
      @buffer[@sp]
    end

    @[AlwaysInline]
    def pop_i32 : Int32
      pop.as_i32
    end

    @[AlwaysInline]
    def pop_i64 : Int64
      pop.as_i64
    end

    @[AlwaysInline]
    def pop_f32 : Float32
      pop.as_f32
    end

    @[AlwaysInline]
    def pop_f64 : Float64
      pop.as_f64
    end

    @[AlwaysInline]
    def pop_v128 : V128
      pop.as_v128
    end

    @[AlwaysInline]
    def pop_func_ref : UInt32?
      pop.as_func_ref
    end

    @[AlwaysInline]
    def pop_extern_ref : UInt32?
      pop.as_extern_ref
    end

    @[AlwaysInline]
    def peek : Value
      raise Error::StackUnderflow.new if @sp == 0
      @buffer[@sp - 1]
    end

    @[AlwaysInline]
    def size : Int32
      @sp
    end

    @[AlwaysInline]
    def empty? : Bool
      @sp == 0
    end

    @[AlwaysInline]
    def clear : Nil
      @sp = 0
    end

    @[AlwaysInline]
    def truncate(new_size : Int32) : Nil
      @sp = new_size if new_size < @sp
    end

    # Get value at depth (0 = top of stack)
    @[AlwaysInline]
    def at(depth : Int32) : Value
      raise Error::StackUnderflow.new if depth >= @sp || depth < 0
      @buffer[@sp - 1 - depth]
    end

    # Drop n values from stack
    @[AlwaysInline]
    def drop(n : Int32) : Nil
      raise Error::StackUnderflow.new if n > @sp
      @sp -= n
    end

    @[AlwaysInline]
    def unsafe_buffer : Pointer(Value)
      @buffer
    end
  end

  # Control frame for tracking blocks during execution
  struct ControlFrame
    enum Kind
      Block
      Loop
      If
      Function
    end

    getter kind : Kind
    getter arity : Int32        # Number of return values
    getter stack_height : Int32 # Height of value stack when entered
    getter continuation : Int32 # PC to jump to on normal exit
    getter else_pc : Int32?     # PC of else branch (for if blocks)

    def initialize(@kind : Kind, @arity : Int32, @stack_height : Int32,
                   @continuation : Int32, @else_pc : Int32? = nil)
    end

    def loop? : Bool
      @kind.loop?
    end

    def if? : Bool
      @kind.if?
    end

    def function? : Bool
      @kind.function?
    end
  end

  # Control stack for tracking block nesting
  class ControlStack
    @stack : Array(ControlFrame)
    @max_size : Int32

    def initialize(max_size : Int32 = 65536)
      @stack = [] of ControlFrame
      @max_size = max_size
    end

    def push(frame : ControlFrame) : Nil
      raise Error::StackOverflow.new if @stack.size >= @max_size
      @stack << frame
    end

    def pop : ControlFrame
      raise Error::ControlStackUnderflow.new if @stack.empty?
      @stack.pop
    end

    def peek : ControlFrame
      raise Error::ControlStackUnderflow.new if @stack.empty?
      @stack.last
    end

    # Get frame at label depth (0 = current frame)
    def label(depth : UInt32) : ControlFrame
      idx = @stack.size - 1 - depth.to_i
      raise Error::InvalidLabelDepth.new(depth) if idx < 0
      @stack[idx]
    end

    def size : Int32
      @stack.size
    end

    def empty? : Bool
      @stack.empty?
    end

    def clear : Nil
      @stack.clear
    end
  end
end
