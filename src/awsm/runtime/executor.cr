require "logit"

# Core WebAssembly runtime execution engine.
#
# ```
# store = Awsm::Runtime::Store.new
# executor = Awsm::Runtime::Executor.new(store)
# ```
module Awsm::Runtime
  # The executor manages the execution context for running WebAssembly instructions.
  #
  # The `Executor` class is responsible for executing WebAssembly bytecode by managing
  # the operand stack, control flow stack, local variables, and program counter. It
  # implements the WebAssembly execution semantics including all instruction types,
  # control flow (blocks, loops, branches), and function calls.
  #
  # ## Execution Model
  #
  # The executor uses a stack-based execution model with:
  # - **Operand Stack**: Holds intermediate values during computation
  # - **Control Stack**: Tracks control flow frames (blocks, loops, if statements, functions)
  # - **Locals**: Function parameters and local variables
  # - **Program Counter**: Tracks the current instruction being executed
  #
  # ## Execution Limits
  #
  # The executor supports configurable execution limits to prevent resource exhaustion:
  # - Maximum instruction count (gas metering)
  # - Maximum call stack depth
  # - Maximum memory and table sizes
  #
  # ## Example
  #
  # ```
  # store = Awsm::Runtime::Store.new
  # executor = Awsm::Runtime::Executor.new(store)
  #
  # # Execute a function by index
  # results = executor.call(func_idx, [Awsm::Value.i32(42)])
  # ```
  class Executor
    # The store containing all runtime instances
    getter store : Store

    # The operand stack for intermediate values
    getter operand_stack : OperandStack

    # The control stack for managing control flow
    getter control_stack : ControlStack

    # Number of instructions executed (for gas metering)
    getter instruction_count : UInt64

    # Execution limits configuration
    getter limits : ExecutionLimits

    # Unified V8-style JIT tiering configuration (Baseline -> Optimized)
    property jit_config : JIT::JitConfig = JIT::JitConfig.default

    # Instance address spaces for the currently executing module instance.
    # These must be set by the caller (ModuleInstance) before executing any code,
    # otherwise memory/table/global ops may accidentally read from the wrong store entries
    # when multiple modules share a Store (as in the conformance runner).
    property memory_addrs : Array(UInt32)? = nil
    property table_addrs : Array(UInt32)? = nil
    property function_addrs : Array(UInt32)? = nil

    # The module currently being executed (set by ModuleInstance).
    #
    # Needed for correct block type index arity lookups (`block_type.type_index?`)
    # which reference the module's type section.
    @current_module : AST::Module? = nil

    @locals : Array(Value)
    @pc : Int32            # Program counter
    @branch_depth : Int32? # Track pending branches (nil = no branch, N = branch to depth N)
    @call_depth : UInt32   # Current call depth (for call stack limit checking)

    # Creates a new executor.
    #
    # Parameters:
    # - `store`: The store containing runtime instances
    # - `limits`: Execution limits to prevent resource exhaustion (defaults to unlimited)
    def initialize(@store : Store, @limits : ExecutionLimits = ExecutionLimits.unlimited)
      @operand_stack = OperandStack.new
      @control_stack = ControlStack.new
      @locals = [] of Value
      @pc = 0
      @branch_depth = nil
      @instruction_count = 0_u64
      @current_module = nil
      @call_depth = 0_u32
    end

    # Sets the current module instance address spaces for this executor call.
    #
    # ModuleInstance MUST call this before executing any wasm code, otherwise memory/table ops
    # will not know which store indices correspond to the module's memory/table 0.
    def set_instance_addrs(
      *,
      memory_addrs : Array(UInt32),
      table_addrs : Array(UInt32)? = nil,
      function_addrs : Array(UInt32)? = nil,
      current_module : AST::Module? = nil,
    ) : Nil
      @memory_addrs = memory_addrs
      @table_addrs = table_addrs if table_addrs
      @function_addrs = function_addrs if function_addrs
      @current_module = current_module if current_module
    end

    # Resets the instruction counter to zero.
    #
    # Useful when reusing an executor for multiple function calls with independent
    # gas limits.
    def reset_instruction_count : Nil
      @instruction_count = 0_u64
    end

    # Executes a function call by index.
    #
    # This is the main entry point for executing WebAssembly functions. It handles
    # both WASM functions and host functions transparently.
    #
    # Parameters:
    # - `func_idx`: The index of the function to call in the store
    # - `args`: Array of arguments matching the function's parameter types
    #
    # Returns an array of values matching the function's result types.
    # Raises `Error::WrongNumberOfArguments` if the argument count doesn't match.
    #
    # ```
    # results = executor.call(0_u32, [Awsm::Value.i32(10), Awsm::Value.i32(20)])
    # results[0].as_i32 # => 30
    # ```
    def call(func_idx : UInt32, args : Array(Value)) : Array(Value)
      func = @store.function(func_idx)

      # Validate argument count
      if args.size != func.type.params.types.size
        raise Error::WrongNumberOfArguments.new(
          func.type.params.types.size,
          args.size
        )
      end

      # Dispatch based on function type
      case func
      when Store::WasmFunction
        # ModuleInstance is responsible for setting @current_module via `set_instance_addrs`.
        # This avoids relying on Store::WasmFunction carrying module context.
        execute_function(func, args)
      when Store::HostFunction
        func.invoke(args)
      else
        raise "Unknown function type: #{func.class}"
      end
    end

    # Executes a sequence of instructions without a function frame.
    #
    # This method is used for executing initializer expressions (for globals,
    # data segments, and element segments) which don't have function frames.
    #
    # Parameters:
    # - `instructions`: Array of instructions to execute
    def execute_function_body(instructions : Array(AST::Instruction)) : Nil
      saved_pc = @pc
      @pc = 0
      execute_block(instructions)
      @pc = saved_pc
    end

    # Executes a WebAssembly function.
    #
    # This method sets up the execution context for a WASM function, including
    # local variables, the function frame, and executes the function body.
    #
    # Parameters:
    # - `func`: The WASM function instance to execute
    # - `args`: Array of arguments matching the function's parameter types
    #
    # Returns an array of values matching the function's result types.
    # Raises `Error::CallStackLimitExceeded`, `Error::GasExhausted`, or `Error::RuntimeError`
    # if execution traps or JIT compilation fails.
    #
    # ```
    # results = executor.execute_function(wasm_func, [Awsm::Value.i32(5)])
    # ```
    def execute_function(func : Store::WasmFunction, args : Array(Value)) : Array(Value)
      # 100% JIT-only execution (with JIT gas metering & exact instruction counting)!
      mem64 = if addrs = @memory_addrs
                !addrs.empty? && @store.memory(addrs[0]).memory64?
              else
                false
              end
      jit_fn = func.jit_function(@jit_config, gas_metering: true, memory64: mem64)
      raise Error::RuntimeError.new("JIT compilation failed for function") unless jit_fn
      func.jit_call_count &+= 1_u32
      bc = func.compiled_bytecode
      gas_used = @instruction_count
      begin
        res = JIT::Engine.run(
          jit_fn, args, @store, @memory_addrs, @limits, @jit_config,
          func.jit_func_table, func.jit_func_table_size, nil,
          pointerof(gas_used), bc.try(&.helper_ops),
          @table_addrs, @function_addrs, @current_module,
          @tag_addrs, bc.try(&.try_tables)
        ).not_nil!
        @instruction_count = gas_used
        return res
      ensure
        @instruction_count = gas_used
      end
    end

    # Executes a block of instructions.
    #
    # Continues executing instructions sequentially until the end of the block
    # or until a branch occurs. Branch execution is tracked via `@branch_depth`.
    #
    # Parameters:
    # - `instructions`: Array of instructions to execute
    private def execute_block(instructions : Array(AST::Instruction)) : Nil
      while @pc < instructions.size && @branch_depth.nil?
        instr = instructions[@pc]
        @pc += 1
        execute_instruction(instr)
      end
    end

    # Executes a single instruction.
    #
    # This method dispatches to the appropriate handler based on the instruction
    # type. It also increments the instruction counter and checks gas limits.
    #
    # Parameters:
    # - `instr`: The instruction to execute
    #
    # Raises `GasExhausted` if the instruction limit is exceeded.
    private def execute_instruction(instr : AST::Instruction) : Nil
      # Increment instruction counter and check gas limit
      @instruction_count += 1
      if max_instr = @limits.max_instructions
        if @instruction_count > max_instr
          raise Error::GasExhausted.new(max_instr)
        end
      end

      case instr
      when AST::SimpleInstruction
        execute_simple(instr)
      when AST::I32ConstInstruction
        @operand_stack.push(Value.i32(instr.value))
      when AST::I64ConstInstruction
        @operand_stack.push(Value.i64(instr.value))
      when AST::F32ConstInstruction
        @operand_stack.push(Value.f32(instr.value))
      when AST::F64ConstInstruction
        @operand_stack.push(Value.f64(instr.value))
      when AST::VarInstruction
        execute_var(instr)
      when AST::BlockInstruction
        execute_block_instr(instr)
      when AST::IfInstruction
        execute_if(instr)
      when AST::BrInstruction
        execute_br(instr)
      when AST::BrTableInstruction
        execute_br_table(instr)
      when AST::CallInstruction
        execute_call(instr)
      when AST::CallIndirectInstruction
        execute_call_indirect(instr)
      when AST::MemoryInstruction
        execute_memory(instr)
      when AST::MemorySizeGrowInstruction
        execute_memory_size_grow(instr)
      when AST::RefNullInstruction
        execute_ref_null(instr)
      when AST::RefFuncInstruction
        execute_ref_func(instr)
      when AST::TableInstruction
        execute_table(instr)
      when AST::FcInstruction
        execute_fc(instr)
      when AST::MemoryInitInstruction
        execute_memory_init(instr)
      when AST::DataDropInstruction
        execute_data_drop(instr)
      when AST::MemoryCopyInstruction
        execute_memory_copy(instr)
      when AST::MemoryFillInstruction
        execute_memory_fill(instr)
      when AST::TableInitInstruction
        execute_table_init(instr)
      when AST::ElemDropInstruction
        execute_elem_drop(instr)
      when AST::TableCopyInstruction
        execute_table_copy(instr)
      when AST::TableGrowInstruction
        execute_table_grow_instr(instr)
      when AST::TableSizeInstruction
        execute_table_size_instr(instr)
      when AST::TableFillInstruction
        execute_table_fill_instr(instr)
      when AST::SimdInstruction
        execute_simd(instr)
      when AST::SimdConstInstruction
        execute_simd_const(instr)
      when AST::SimdShuffleInstruction
        execute_simd_shuffle(instr)
      when AST::SimdLaneInstruction
        execute_simd_lane(instr)
      when AST::SimdMemInstruction
        execute_simd_mem(instr)
      when AST::SimdMemLaneInstruction
        execute_simd_mem_lane(instr)
      when AST::ReturnCallInstruction
        execute_return_call(instr)
      when AST::ReturnCallIndirectInstruction
        execute_return_call_indirect(instr)
      when AST::CallRefInstruction
        execute_call_ref(instr)
      when AST::ReturnCallRefInstruction
        execute_return_call_ref(instr)
      when AST::BrOnNullInstruction
        execute_br_on_null(instr)
      when AST::ThrowInstruction
        execute_throw(instr)
      when AST::TryTableInstruction
        execute_try_table(instr)
      when AST::GcSimpleInstruction
        execute_gc_simple(instr)
      when AST::GcTypeInstruction
        execute_gc_type(instr)
      when AST::GcStructFieldInstruction
        execute_gc_struct_field(instr)
      when AST::GcArrayNewFixedInstruction
        execute_gc_array_new_fixed(instr)
      when AST::GcArraySegInstruction
        execute_gc_array_seg(instr)
      when AST::GcArrayCopyInstruction
        execute_gc_array_copy(instr)
      when AST::GcRefCastInstruction
        execute_gc_ref_cast(instr)
      when AST::GcBrOnCastInstruction
        execute_gc_br_on_cast(instr)
      else
        raise "Unimplemented instruction: #{instr.class}"
      end
    end

    # Execute simple (no-argument) instructions
    private def execute_simple(instr : AST::SimpleInstruction) : Nil
      case instr.opcode
      when .nop?
        # Do nothing
      when .unreachable?
        raise Error::Unreachable.new
      when .return?
        # Return is handled as a branch to the function frame
        depth = @control_stack.size - 1
        perform_branch(depth.to_u32)
      when .drop?
        @operand_stack.pop
      when .select?
        c = @operand_stack.pop_i32
        val2 = @operand_stack.pop
        val1 = @operand_stack.pop
        @operand_stack.push(c != 0 ? val1 : val2)
      when .throw_ref?
        execute_throw_ref
      when .ref_eq?
        b = @operand_stack.pop
        a = @operand_stack.pop
        @operand_stack.push(Value.i32(a.ref_eq?(b) ? 1 : 0))
      when .ref_as_non_null?
        val = @operand_stack.pop
        raise Error::Trap.new("null reference") if val.is_null_ref?
        @operand_stack.push(val)

        # i32 arithmetic
      when .i32_add?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a &+ b))
      when .i32_sub?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a &- b))
      when .i32_mul?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a &* b))
      when .i32_div_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        raise Error::DivisionByZero.new if b == 0
        raise Error::IntegerOverflow.new("i32.div_s") if a == Int32::MIN && b == -1

        # Wasm signed division is truncating toward zero.
        # Crystal's `//` is floored division, so negative quotients differ by 1 in many cases.
        @operand_stack.push(Value.i32(a.tdiv(b)))
      when .i32_div_u?
        # Normalize to UInt64 so we can safely handle the full unsigned i32 domain and
        # avoid any host overflow paths, then truncate back to 32-bit.
        # IMPORTANT: `to_u32` on a negative Int32 can raise host overflow.
        # WASM i32 values are 32-bit bit-patterns, so reinterpret the bits instead.
        b_u32 = @operand_stack.pop_i32.unsafe_as(UInt32)
        a_u32 = @operand_stack.pop_i32.unsafe_as(UInt32)
        raise Error::DivisionByZero.new if b_u32 == 0_u32

        q_u32 = ((a_u32.to_u64 // b_u32.to_u64) & 0xFFFF_FFFF_u64).to_u32
        @operand_stack.push(Value.i32(q_u32.unsafe_as(Int32)))
      when .i32_rem_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        raise Error::DivisionByZero.new if b == 0

        # Wasm signed remainder is defined in terms of truncating division:
        #   a - trunc(a / b) * b
        # Crystal's `%` pairs with floored division, so it differs for negative operands.
        #
        # Special case: INT_MIN % -1 is defined to be 0 in Wasm, but Crystal's remainder
        # may overflow internally computing the quotient, so avoid host overflow.
        if a == Int32::MIN && b == -1
          @operand_stack.push(Value.i32(0))
        else
          @operand_stack.push(Value.i32(a.remainder(b)))
        end
      when .i32_rem_u?
        # Normalize to UInt64 so we can safely handle the full unsigned i32 domain and
        # avoid any host overflow paths, then truncate back to 32-bit.
        # IMPORTANT: `to_u32` on a negative Int32 can raise host overflow.
        # WASM i32 values are 32-bit bit-patterns, so reinterpret the bits instead.
        b_u32 = @operand_stack.pop_i32.unsafe_as(UInt32)
        a_u32 = @operand_stack.pop_i32.unsafe_as(UInt32)
        raise Error::DivisionByZero.new if b_u32 == 0_u32

        r_u32 = ((a_u32.to_u64 % b_u32.to_u64) & 0xFFFF_FFFF_u64).to_u32
        @operand_stack.push(Value.i32(r_u32.unsafe_as(Int32)))

        # i32 bitwise
      when .i32_and?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a & b))
      when .i32_or?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a | b))
      when .i32_xor?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a ^ b))
      when .i32_shl?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a << (b % 32)))
      when .i32_shr_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a >> (b % 32)))
      when .i32_shr_u?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32((a >> (b % 32)).unsafe_as(Int32)))
      when .i32_rotl?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a.rotate_left(b % 32).unsafe_as(Int32)))
      when .i32_rotr?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a.rotate_right(b % 32).unsafe_as(Int32)))

        # i32 unary
      when .i32_clz?
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a.leading_zeros_count.to_i32))
      when .i32_ctz?
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a.trailing_zeros_count.to_i32))
      when .i32_popcnt?
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a.popcount.to_i32))

        # i32 comparison
      when .i32_eqz?
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a == 0 ? 1 : 0))
      when .i32_eq?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a == b ? 1 : 0))
      when .i32_ne?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a != b ? 1 : 0))
      when .i32_lt_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a < b ? 1 : 0))
      when .i32_lt_u?
        b = @operand_stack.pop_i32.unsafe_as(UInt32)
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a < b ? 1 : 0))
      when .i32_gt_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a > b ? 1 : 0))
      when .i32_gt_u?
        b = @operand_stack.pop_i32.unsafe_as(UInt32)
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a > b ? 1 : 0))
      when .i32_le_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a <= b ? 1 : 0))
      when .i32_le_u?
        b = @operand_stack.pop_i32.unsafe_as(UInt32)
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a <= b ? 1 : 0))
      when .i32_ge_s?
        b = @operand_stack.pop_i32
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i32(a >= b ? 1 : 0))
      when .i32_ge_u?
        b = @operand_stack.pop_i32.unsafe_as(UInt32)
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i32(a >= b ? 1 : 0))

        # i64 unary
      when .i64_clz?
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i64(a.leading_zeros_count.to_i64))
      when .i64_ctz?
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i64(a.trailing_zeros_count.to_i64))
      when .i64_popcnt?
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i64(a.popcount.to_i64))

        # i64 arithmetic
      when .i64_add?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a &+ b))
      when .i64_sub?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a &- b))
      when .i64_mul?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a &* b))
      when .i64_div_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        raise Error::DivisionByZero.new if b == 0
        raise Error::IntegerOverflow.new("i64.div_s") if a == Int64::MIN && b == -1

        # Wasm signed division is truncating toward zero.
        @operand_stack.push(Value.i64(a.tdiv(b)))
      when .i64_div_u?
        # IMPORTANT: `to_u64` on a negative Int64 can raise host overflow.
        # WASM i64 values are 64-bit bit-patterns, so reinterpret the bits instead.
        b = @operand_stack.pop_i64.unsafe_as(UInt64)
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        raise Error::DivisionByZero.new if b == 0

        q = a // b
        # Wasm i64 values are 64-bit bit-patterns; converting a UInt64 quotient into i64
        # must preserve the bit pattern (wrap), not overflow-check.
        @operand_stack.push(Value.i64(q.unsafe_as(Int64)))
      when .i64_rem_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        raise Error::DivisionByZero.new if b == 0

        # Wasm signed remainder is defined in terms of truncating division:
        #   a - trunc(a / b) * b
        # Crystal's `%` pairs with floored division, so it differs for negative operands.
        #
        # Special case: INT_MIN % -1 is defined to be 0 in Wasm, but Crystal's remainder
        # may overflow internally computing the quotient, so avoid host overflow.
        if a == Int64::MIN && b == -1
          @operand_stack.push(Value.i64(0))
        else
          @operand_stack.push(Value.i64(a.remainder(b)))
        end
      when .i64_rem_u?
        # IMPORTANT: `to_u64` on a negative Int64 can raise host overflow.
        # WASM i64 values are 64-bit bit-patterns, so reinterpret the bits instead.
        b = @operand_stack.pop_i64.unsafe_as(UInt64)
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        raise Error::DivisionByZero.new if b == 0
        r = a % b
        # Wasm i64 values are 64-bit bit-patterns; converting a UInt64 remainder into i64
        # must preserve the bit pattern (wrap), not overflow-check.
        @operand_stack.push(Value.i64(r.unsafe_as(Int64)))

        # i64 bitwise
      when .i64_and?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a & b))
      when .i64_or?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a | b))
      when .i64_xor?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a ^ b))
      when .i64_shl?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a << (b % 64)))
      when .i64_shr_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i64(a >> (b % 64)))
      when .i64_shr_u?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i64((a >> (b % 64)).unsafe_as(Int64)))
      when .i64_rotl?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i64(a.rotate_left(b % 64).unsafe_as(Int64)))
      when .i64_rotr?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i64(a.rotate_right(b % 64).unsafe_as(Int64)))

        # i64 comparison
      when .i64_eqz?
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a == 0 ? 1 : 0))
      when .i64_eq?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a == b ? 1 : 0))
      when .i64_ne?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a != b ? 1 : 0))
      when .i64_lt_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a < b ? 1 : 0))
      when .i64_lt_u?
        b = @operand_stack.pop_i64.unsafe_as(UInt64)
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i32(a < b ? 1 : 0))
      when .i64_gt_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a > b ? 1 : 0))
      when .i64_gt_u?
        b = @operand_stack.pop_i64.unsafe_as(UInt64)
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i32(a > b ? 1 : 0))
      when .i64_le_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a <= b ? 1 : 0))
      when .i64_le_u?
        b = @operand_stack.pop_i64.unsafe_as(UInt64)
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i32(a <= b ? 1 : 0))
      when .i64_ge_s?
        b = @operand_stack.pop_i64
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.i32(a >= b ? 1 : 0))
      when .i64_ge_u?
        b = @operand_stack.pop_i64.unsafe_as(UInt64)
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.i32(a >= b ? 1 : 0))

        # f32 unary - use bit manipulation to preserve NaN payloads
      when .f32_abs?
        a = @operand_stack.pop_f32
        bits = a.unsafe_as(UInt32)
        result_bits = bits & 0x7FFFFFFF_u32 # Clear sign bit
        @operand_stack.push(Value.f32(result_bits.unsafe_as(Float32)))
      when .f32_neg?
        a = @operand_stack.pop_f32
        bits = a.unsafe_as(UInt32)
        result_bits = bits ^ 0x80000000_u32 # Toggle sign bit
        @operand_stack.push(Value.f32(result_bits.unsafe_as(Float32)))
      when .f32_ceil?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a.ceil.to_f32))
      when .f32_floor?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a.floor.to_f32))
      when .f32_trunc?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a.trunc.to_f32))
      when .f32_nearest?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a.round.to_f32))
      when .f32_sqrt?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(Math.sqrt(a).to_f32))

        # f32 arithmetic
      when .f32_add?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a + b))
      when .f32_sub?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a - b))
      when .f32_mul?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a * b))
      when .f32_div?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f32(a / b))
      when .f32_min?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        # Wasm min/max semantics:
        # - If either operand is NaN, the result is NaN (propagate a NaN).
        # - min(-0.0, +0.0) = -0.0 ; max(-0.0, +0.0) = +0.0
        if a.nan? || b.nan?
          @operand_stack.push(Value.f32(Float32::NAN))
        elsif a == 0.0_f32 && b == 0.0_f32
          # Prefer -0.0 for min (if either is negative zero)
          # Crystal sign_bit returns -1 for negative, 1 for positive
          a_neg = a.sign_bit < 0
          b_neg = b.sign_bit < 0
          @operand_stack.push(Value.f32(a_neg || b_neg ? -0.0_f32 : 0.0_f32))
        else
          @operand_stack.push(Value.f32(a < b ? a : b))
        end
      when .f32_max?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        # Wasm min/max semantics:
        # - If either operand is NaN, the result is NaN (propagate a NaN).
        # - min(-0.0, +0.0) = -0.0 ; max(-0.0, +0.0) = +0.0
        if a.nan? || b.nan?
          @operand_stack.push(Value.f32(Float32::NAN))
        elsif a == 0.0_f32 && b == 0.0_f32
          # Prefer +0.0 for max (only -0.0 if both are negative zero)
          # Crystal sign_bit returns -1 for negative, 1 for positive
          a_neg = a.sign_bit < 0
          b_neg = b.sign_bit < 0
          @operand_stack.push(Value.f32(a_neg && b_neg ? -0.0_f32 : 0.0_f32))
        else
          @operand_stack.push(Value.f32(a > b ? a : b))
        end
      when .f32_copysign?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        # Wasm copysign is a bit-level operation:
        # - result magnitude comes from `a`
        # - result sign bit comes from `b`
        # This must preserve signed zero and NaN sign bits (do not use numeric comparisons).
        a_bits = a.unsafe_as(UInt32)
        b_bits = b.unsafe_as(UInt32)
        res_bits = (a_bits & 0x7FFF_FFFF_u32) | (b_bits & 0x8000_0000_u32)
        @operand_stack.push(Value.f32(res_bits.unsafe_as(Float32)))

        # f32 comparison
      when .f32_eq?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a == b ? 1 : 0))
      when .f32_ne?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a != b ? 1 : 0))
      when .f32_lt?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a < b ? 1 : 0))
      when .f32_gt?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a > b ? 1 : 0))
      when .f32_le?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a <= b ? 1 : 0))
      when .f32_ge?
        b = @operand_stack.pop_f32
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a >= b ? 1 : 0))

        # f64 unary - use bit manipulation to preserve NaN payloads
      when .f64_abs?
        a = @operand_stack.pop_f64
        bits = a.unsafe_as(UInt64)
        result_bits = bits & 0x7FFFFFFFFFFFFFFF_u64 # Clear sign bit
        @operand_stack.push(Value.f64(result_bits.unsafe_as(Float64)))
      when .f64_neg?
        a = @operand_stack.pop_f64
        bits = a.unsafe_as(UInt64)
        result_bits = bits ^ 0x8000000000000000_u64 # Toggle sign bit
        @operand_stack.push(Value.f64(result_bits.unsafe_as(Float64)))
      when .f64_ceil?
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a.ceil))
      when .f64_floor?
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a.floor))
      when .f64_trunc?
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a.trunc))
      when .f64_nearest?
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a.round))
      when .f64_sqrt?
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(Math.sqrt(a)))

        # f64 arithmetic
      when .f64_add?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a + b))
      when .f64_sub?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a - b))
      when .f64_mul?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a * b))
      when .f64_div?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.f64(a / b))
      when .f64_min?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        # Wasm min/max semantics:
        # - If either operand is NaN, the result is NaN (propagate a NaN).
        # - min(-0.0, +0.0) = -0.0 ; max(-0.0, +0.0) = +0.0
        if a.nan? || b.nan?
          @operand_stack.push(Value.f64(Float64::NAN))
        elsif a == 0.0_f64 && b == 0.0_f64
          # Prefer -0.0 for min (if either is negative zero)
          # Crystal sign_bit returns -1 for negative, 1 for positive
          a_neg = a.sign_bit < 0
          b_neg = b.sign_bit < 0
          @operand_stack.push(Value.f64(a_neg || b_neg ? -0.0_f64 : 0.0_f64))
        else
          @operand_stack.push(Value.f64(a < b ? a : b))
        end
      when .f64_max?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        # Wasm min/max semantics:
        # - If either operand is NaN, the result is NaN (propagate a NaN).
        # - min(-0.0, +0.0) = -0.0 ; max(-0.0, +0.0) = +0.0
        if a.nan? || b.nan?
          @operand_stack.push(Value.f64(Float64::NAN))
        elsif a == 0.0_f64 && b == 0.0_f64
          # Prefer +0.0 for max (only -0.0 if both are negative zero)
          # Crystal sign_bit returns -1 for negative, 1 for positive
          a_neg = a.sign_bit < 0
          b_neg = b.sign_bit < 0
          @operand_stack.push(Value.f64(a_neg && b_neg ? -0.0_f64 : 0.0_f64))
        else
          @operand_stack.push(Value.f64(a > b ? a : b))
        end
      when .f64_copysign?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        # Wasm copysign is a bit-level operation:
        # - result magnitude comes from `a`
        # - result sign bit comes from `b`
        # This must preserve signed zero and NaN sign bits (do not use numeric comparisons).
        a_bits = a.unsafe_as(UInt64)
        b_bits = b.unsafe_as(UInt64)
        res_bits = (a_bits & 0x7FFF_FFFF_FFFF_FFFF_u64) | (b_bits & 0x8000_0000_0000_0000_u64)
        @operand_stack.push(Value.f64(res_bits.unsafe_as(Float64)))

        # f64 comparison
      when .f64_eq?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i32(a == b ? 1 : 0))
      when .f64_ne?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i32(a != b ? 1 : 0))
      when .f64_lt?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i32(a < b ? 1 : 0))
      when .f64_gt?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i32(a > b ? 1 : 0))
      when .f64_le?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i32(a <= b ? 1 : 0))
      when .f64_ge?
        b = @operand_stack.pop_f64
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i32(a >= b ? 1 : 0))

        # Conversions
      when .i32_wrap_i64?
        a = @operand_stack.pop_i64
        # WASM wrap just takes the low 32 bits, no overflow check
        @operand_stack.push(Value.i32((a & 0xFFFFFFFF).to_i32!))
      when .i32_trunc_f32_s?
        a = @operand_stack.pop_f32
        # Wasm semantics:
        # - NaN traps (invalid conversion)
        # - +/-inf traps (integer overflow)
        # - out of range traps (integer overflow)
        # Note: Int32::MAX.to_f32 rounds up to 2147483648.0, so we check truncated value
        raise Error::InvalidConversion.new("f32", "i32") if a.nan?
        raise Error::IntegerOverflow.new("i32.trunc_f32_s") if a.infinite?
        truncated = a.trunc
        # Valid range: [-2^31, 2^31-1]. Since f32 can't represent 2^31-1 exactly, check >= 2^31
        raise Error::IntegerOverflow.new("i32.trunc_f32_s") if truncated < -2147483648_f32 || truncated >= 2147483648_f32
        @operand_stack.push(Value.i32(truncated.to_i32!))
      when .i32_trunc_f32_u?
        a = @operand_stack.pop_f32
        raise Error::InvalidConversion.new("f32", "i32") if a.nan?
        raise Error::IntegerOverflow.new("i32.trunc_f32_u") if a.infinite?
        # valid range is [0, 2^32-1]; check truncated value. Use >= 2^32 since f32 can't represent 2^32-1 exactly
        truncated = a.trunc
        raise Error::IntegerOverflow.new("i32.trunc_f32_u") if truncated < 0_f32 || truncated >= 4_294_967_296_f32
        u = truncated.to_u64
        @operand_stack.push(Value.i32(u.to_u32!.unsafe_as(Int32)))
      when .i32_trunc_f64_s?
        a = @operand_stack.pop_f64
        raise Error::InvalidConversion.new("f64", "i32") if a.nan?
        raise Error::IntegerOverflow.new("i32.trunc_f64_s") if a.infinite?
        truncated = a.trunc
        # f64 can represent 2^31-1 exactly, so use > for upper bound
        raise Error::IntegerOverflow.new("i32.trunc_f64_s") if truncated < -2147483648_f64 || truncated > 2147483647_f64
        @operand_stack.push(Value.i32(truncated.to_i32!))
      when .i32_trunc_f64_u?
        a = @operand_stack.pop_f64
        raise Error::InvalidConversion.new("f64", "i32") if a.nan?
        raise Error::IntegerOverflow.new("i32.trunc_f64_u") if a.infinite?
        # valid range is [0, 2^32-1]; f64 can represent these exactly
        truncated = a.trunc
        raise Error::IntegerOverflow.new("i32.trunc_f64_u") if truncated < 0_f64 || truncated > 4_294_967_295_f64
        u = truncated.to_u64
        @operand_stack.push(Value.i32(u.to_u32!.unsafe_as(Int32)))
      when .i64_extend_i32_s?
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.i64(a.to_i64))
      when .i64_extend_i32_u?
        # Wasm i32 values are 32-bit bit-patterns. Extending unsigned must reinterpret bits as u32,
        # not overflow-check a signed->unsigned conversion.
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.i64(a.to_i64))
      when .i64_trunc_f32_s?
        a = @operand_stack.pop_f32
        raise Error::InvalidConversion.new("f32", "i64") if a.nan?
        raise Error::IntegerOverflow.new("i64.trunc_f32_s") if a.infinite?
        truncated = a.trunc.to_f64 # Use f64 for precise range check
        # Valid range: [-2^63, 2^63-1]. Since neither f32 nor f64 can represent 2^63-1 exactly, use >= 2^63
        raise Error::IntegerOverflow.new("i64.trunc_f32_s") if truncated < -9223372036854775808_f64 || truncated >= 9223372036854775808_f64
        @operand_stack.push(Value.i64(truncated.to_i64!))
      when .i64_trunc_f32_u?
        a = @operand_stack.pop_f32
        raise Error::InvalidConversion.new("f32", "i64") if a.nan?
        raise Error::IntegerOverflow.new("i64.trunc_f32_u") if a.infinite?
        # valid range is [0, 2^64-1]; check truncated value (small negatives like -0x1p-149 truncate to 0)
        truncated = a.trunc.to_f64
        raise Error::IntegerOverflow.new("i64.trunc_f32_u") if truncated < 0_f64
        # 2^64 = 18446744073709551616.0; values >= 2^64 trap
        raise Error::IntegerOverflow.new("i64.trunc_f32_u") if truncated >= 18_446_744_073_709_551_616_f64
        @operand_stack.push(Value.i64(truncated.to_u64!.unsafe_as(Int64)))
      when .i64_trunc_f64_s?
        a = @operand_stack.pop_f64
        raise Error::InvalidConversion.new("f64", "i64") if a.nan?
        raise Error::IntegerOverflow.new("i64.trunc_f64_s") if a.infinite?
        truncated = a.trunc
        # Int64::MAX.to_f64 rounds up, so check truncated value against exact bounds
        raise Error::IntegerOverflow.new("i64.trunc_f64_s") if truncated < -9223372036854775808_f64 || truncated >= 9223372036854775808_f64
        @operand_stack.push(Value.i64(truncated.to_i64!))
      when .i64_trunc_f64_u?
        a = @operand_stack.pop_f64
        raise Error::InvalidConversion.new("f64", "i64") if a.nan?
        raise Error::IntegerOverflow.new("i64.trunc_f64_u") if a.infinite?
        # valid range is [0, 2^64-1]; check truncated value (small negatives truncate to 0)
        truncated = a.trunc
        raise Error::IntegerOverflow.new("i64.trunc_f64_u") if truncated < 0_f64
        # 2^64 = 18446744073709551616.0; values >= 2^64 trap
        raise Error::IntegerOverflow.new("i64.trunc_f64_u") if truncated >= 18_446_744_073_709_551_616_f64
        @operand_stack.push(Value.i64(truncated.to_u64!.unsafe_as(Int64)))
      when .f32_convert_i32_s?
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.f32(a.to_f32))
      when .f32_convert_i32_u?
        # Unsigned conversion must treat the i32 as a 32-bit bit-pattern (two's complement),
        # not attempt a checked signed->unsigned conversion.
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.f32(a.to_f32))
      when .f32_convert_i64_s?
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.f32(a.to_f32))
      when .f32_convert_i64_u?
        # Unsigned conversion must treat the i64 as a 64-bit bit-pattern (two's complement),
        # not attempt a checked signed->unsigned conversion.
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.f32(a.to_f32))
      when .f32_demote_f64?
        a = @operand_stack.pop_f64
        # WASM demote: Crystal's to_f32 throws OverflowError for large values.
        # IEEE-754 rounding: values close to Float32::MAX should round to it, not infinity.
        # The threshold is Float32::MAX + 0.5 ULP = Float32::MAX + 0.5 * 2^104
        # = 3.4028235677973366e+38 (exactly, as f64)
        max_roundable = 3.4028235677973366e+38_f64
        result = if a.nan?
                   Float32::NAN
                 elsif a >= max_roundable
                   Float32::INFINITY
                 elsif a <= -max_roundable
                   -Float32::INFINITY
                 elsif a > Float32::MAX.to_f64
                   Float32::MAX
                 elsif a < -Float32::MAX.to_f64
                   -Float32::MAX
                 else
                   a.to_f32
                 end
        @operand_stack.push(Value.f32(result))
      when .f64_convert_i32_s?
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.f64(a.to_f64))
      when .f64_convert_i32_u?
        # Unsigned conversion must treat the i32 as a 32-bit bit-pattern (two's complement),
        # not attempt a checked signed->unsigned conversion.
        a = @operand_stack.pop_i32.unsafe_as(UInt32)
        @operand_stack.push(Value.f64(a.to_f64))
      when .f64_convert_i64_s?
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.f64(a.to_f64))
      when .f64_convert_i64_u?
        # Unsigned conversion must treat the i64 as a 64-bit bit-pattern (two's complement),
        # not attempt a checked signed->unsigned conversion.
        a = @operand_stack.pop_i64.unsafe_as(UInt64)
        @operand_stack.push(Value.f64(a.to_f64))
      when .f64_promote_f32?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.f64(a.to_f64))

        # Reinterpret (bit casting)
      when .i32_reinterpret_f32?
        a = @operand_stack.pop_f32
        @operand_stack.push(Value.i32(a.unsafe_as(Int32)))
      when .i64_reinterpret_f64?
        a = @operand_stack.pop_f64
        @operand_stack.push(Value.i64(a.unsafe_as(Int64)))
      when .f32_reinterpret_i32?
        a = @operand_stack.pop_i32
        @operand_stack.push(Value.f32(a.unsafe_as(Float32)))
      when .f64_reinterpret_i64?
        a = @operand_stack.pop_i64
        @operand_stack.push(Value.f64(a.unsafe_as(Float64)))

        # Sign-extension operators (sign-extension proposal; now part of the core test suite)
        #
        # Important: these are defined as *bit-level* sign-extension from a smaller width.
        # Do NOT use narrowing conversions like `to_i8`/`to_i16` directly on the full value,
        # because Crystal can raise OverflowError when the value is out of range for the
        # destination type. Instead, mask down to the source width, then sign-extend.
      when .i32_extend8_s?
        a = @operand_stack.pop_i32
        x = a & 0xFF
        x = x - 0x100 if (x & 0x80) != 0
        @operand_stack.push(Value.i32(x))
      when .i32_extend16_s?
        a = @operand_stack.pop_i32
        x = a & 0xFFFF
        x = x - 0x1_0000 if (x & 0x8000) != 0
        @operand_stack.push(Value.i32(x))
      when .i64_extend8_s?
        a = @operand_stack.pop_i64
        x = a & 0xFF_i64
        x = x - 0x100_i64 if (x & 0x80_i64) != 0
        @operand_stack.push(Value.i64(x))
      when .i64_extend16_s?
        a = @operand_stack.pop_i64
        x = a & 0xFFFF_i64
        x = x - 0x1_0000_i64 if (x & 0x8000_i64) != 0
        @operand_stack.push(Value.i64(x))
      when .i64_extend32_s?
        a = @operand_stack.pop_i64
        x = a & 0xFFFF_FFFF_i64
        x = x - 0x1_0000_0000_i64 if (x & 0x8000_0000_i64) != 0
        @operand_stack.push(Value.i64(x))

        # Reference instructions
      when .ref_is_null?
        ref = @operand_stack.pop
        # A reference is null if its ref_val is 0
        is_null = case ref.kind
                  when .func_ref?
                    ref.as_func_ref.nil?
                  when .extern_ref?
                    ref.as_extern_ref.nil?
                  else
                    raise Error::TypeMismatch.new("reference", ref.kind.to_s)
                  end
        @operand_stack.push(Value.i32(is_null ? 1 : 0))
      else
        raise "Unimplemented simple instruction: #{instr.opcode}"
      end
    end

    # Execute variable instructions (local.get, local.set, etc.)
    private def execute_var(instr : AST::VarInstruction) : Nil
      case instr.opcode
      when .local_get?
        raise Error::InvalidLocalIndex.new(instr.index) if instr.index >= @locals.size
        @operand_stack.push(@locals[instr.index])
      when .local_set?
        raise Error::InvalidLocalIndex.new(instr.index) if instr.index >= @locals.size
        @locals[instr.index] = @operand_stack.pop
      when .local_tee?
        raise Error::InvalidLocalIndex.new(instr.index) if instr.index >= @locals.size
        val = @operand_stack.peek
        @locals[instr.index] = val
      when .global_get?
        global = @store.global(instr.index)
        @operand_stack.push(global.get)
      when .global_set?
        global = @store.global(instr.index)
        global.set(@operand_stack.pop)
      else
        raise "Unknown variable instruction: #{instr.opcode}"
      end
    end

    # Execute block/loop instruction
    private def execute_block_instr(instr : AST::BlockInstruction) : Nil
      if instr.opcode.loop?
        execute_loop(instr)
      else
        execute_block_struct(instr)
      end
    end

    # Execute block instruction
    private def execute_block_struct(instr : AST::BlockInstruction) : Nil
      # Determine param and result arity from block type
      param_arity = get_block_arity(instr.block_type, results: false)
      arity = get_block_arity(instr.block_type, results: true)

      # Push control frame
      # The stack_height must be BELOW the params (they're consumed by the block).
      # When branching, we unwind to stack_height and leave arity values on top.
      @control_stack.push(ControlFrame.new(
        kind: ControlFrame::Kind::Block,
        arity: arity,
        stack_height: @operand_stack.size - param_arity,
        continuation: 0 # Not used for blocks (branch exits to after block)
      ))
      # Execute block body
      saved_pc = @pc
      @pc = 0
      execute_block(instr.body)
      @pc = saved_pc

      # Pop control frame
      frame = @control_stack.pop

      # Check if we're branching out of this block
      if bd = @branch_depth
        if bd == 0
          # Branch targets this block - clear branch and continue
          @branch_depth = nil
        else
          # Branch targets outer frame - propagate
          @branch_depth = bd - 1
          return
        end
      end

      # Results are already on stack
    end

    # Execute loop instruction
    private def execute_loop(instr : AST::BlockInstruction) : Nil
      # Determine parameter arity (for loops, branch arity is params, not results)
      param_arity = get_block_arity(instr.block_type, results: false)

      loop do
        # Push control frame
        #
        # IMPORTANT: `stack_height` must represent the operand stack height *at block entry*
        # (before any label parameters are consumed for the loop body). The loop label’s
        # arity is the parameter count, and a branch to the loop re-enters with those
        # parameters on the stack, so the entry height is the current stack size.
        @control_stack.push(ControlFrame.new(
          kind: ControlFrame::Kind::Loop,
          arity: param_arity,
          stack_height: @operand_stack.size, # Params are on stack at entry height
          continuation: 0                    # Branch restarts loop
        ))

        # Execute loop body
        saved_pc = @pc
        @pc = 0
        execute_block(instr.body)
        @pc = saved_pc

        # Pop control frame
        frame = @control_stack.pop

        # Check if we're branching
        if bd = @branch_depth
          if bd == 0
            # Branch targets this loop - restart!
            @branch_depth = nil
            next
          else
            # Branch targets outer frame - exit and propagate
            @branch_depth = bd - 1
            break
          end
        else
          # Normal loop exit
          break
        end
      end
    end

    # Get block arity from block type
    private def get_block_arity(block_type : AST::BlockType, results : Bool) : Int32
      case block_type.kind
      when .empty?
        0
      when .value_type?
        # Single-value result only. Multi-value blocks must come from `.type_index?`.
        results ? 1 : 0
      when .type_index?
        # Multi-value block/loop/if signatures come from the *current module's* type section.
        type_idx = block_type.type_index.not_nil!
        mod = @current_module || raise "Executor missing current module for block type index lookup"
        func_type = mod.types[type_idx]
        results ? func_type.results.types.size : func_type.params.types.size
      when .multi_value?
        # Inline multi-value from text format parsing.
        # Note: MultiValue only stores result types, not params.
        if results
          block_type.result_types.try(&.size) || 0
        else
          0
        end
      else
        0
      end
    end

    # Execute if instruction
    private def execute_if(instr : AST::IfInstruction) : Nil
      condition = @operand_stack.pop_i32

      # Determine param and result arity from block type
      param_arity = get_block_arity(instr.block_type, results: false)
      arity = get_block_arity(instr.block_type, results: true)

      # Push control frame
      # The stack_height must be BELOW the params (they're consumed by the block).
      # When branching, we unwind to stack_height and leave arity values on top.
      @control_stack.push(ControlFrame.new(
        kind: ControlFrame::Kind::If,
        arity: arity,
        stack_height: @operand_stack.size - param_arity,
        continuation: 0
      ))

      # Execute appropriate branch
      saved_pc = @pc
      @pc = 0
      if condition != 0
        execute_block(instr.then_body)
      else
        execute_block(instr.else_body)
      end
      @pc = saved_pc

      # Pop control frame
      frame = @control_stack.pop

      # Check if we're branching out
      if bd = @branch_depth
        if bd == 0
          # Branch targets this if - clear and continue
          @branch_depth = nil
        else
          # Branch targets outer frame - propagate
          @branch_depth = bd - 1
          return
        end
      end

      # Results are already on stack
    end

    # Execute branch instruction (br, br_if, return)
    private def execute_br(instr : AST::BrInstruction) : Nil
      case instr.opcode
      when .br?
        # Unconditional branch
        perform_branch(instr.label_idx)
      when .br_if?
        # Conditional branch
        condition = @operand_stack.pop_i32
        if condition != 0
          perform_branch(instr.label_idx)
        end
      when .return?
        # Return from function - branch to outermost frame
        depth = @control_stack.size - 1
        perform_branch(depth.to_u32)
      else
        raise "Unknown branch opcode: #{instr.opcode}"
      end
    end

    # Execute branch table instruction
    private def execute_br_table(instr : AST::BrTableInstruction) : Nil
      # Pop index (reinterpret i32 bits as u32; negative values are valid indices modulo 2^32)
      index = @operand_stack.pop_i32.unsafe_as(UInt32)

      # Select label (default if index out of bounds)
      label = if index < instr.labels.size
                instr.labels[index]
              else
                instr.default_label
              end

      # Perform the branch
      perform_branch(label)
    end

    # Perform a branch to a given depth
    private def perform_branch(depth : UInt32) : Nil
      # Get target frame
      frame = @control_stack.label(depth)

      # Collect values for the branch
      values = [] of Value
      frame.arity.times { values.unshift(@operand_stack.pop) }

      # Unwind operand stack to frame height
      while @operand_stack.size > frame.stack_height
        @operand_stack.pop
      end

      # Push values back
      values.each { |v| @operand_stack.push(v) }

      # Set branch depth to trigger unwinding
      @branch_depth = depth.to_i32
    end

    # Execute call instruction
    private def execute_call(instr : AST::CallInstruction) : Nil
      # Translate the module-local function index to a store function address.
      func_addr = if (function_addrs = @function_addrs)
                    raise Error::InvalidFunctionIndex.new(instr.func_idx) if instr.func_idx >= function_addrs.size
                    function_addrs[instr.func_idx]
                  else
                    instr.func_idx
                  end
      func = @store.function(func_addr)

      # Pop arguments
      args = [] of Value
      func.type.params.types.size.times do
        args.unshift(@operand_stack.pop)
      end

      # Invoke function based on type
      results = case func
                when Store::WasmFunction
                  # For WASM functions, we need to execute them in a new frame
                  # Save current state - each function invocation has its own control stack,
                  # locals, pc, and branch state per the WASM spec.
                  saved_locals = @locals
                  saved_pc = @pc
                  saved_branch = @branch_depth
                  saved_control_stack = @control_stack

                  # Create a fresh control stack for the nested call
                  @control_stack = ControlStack.new

                  # Execute the function
                  function_results = execute_function(func, args)

                  # Restore state
                  @locals = saved_locals
                  @pc = saved_pc
                  @branch_depth = saved_branch
                  @control_stack = saved_control_stack

                  function_results
                when Store::HostFunction
                  # Host functions handle their own execution
                  func.invoke(args)
                else
                  raise "Unknown function type"
                end

      # Push results
      results.each { |r| @operand_stack.push(r) }
    end

    # Execute call_indirect instruction
    private def execute_call_indirect(instr : AST::CallIndirectInstruction) : Nil
      # Get the expected function type.
      #
      # IMPORTANT: `call_indirect`'s `type_idx` is a type index in the *current module's*
      # type section (not the Store's type space).
      mod = @current_module || raise "Executor missing current module for call_indirect type index lookup"
      expected_type = mod.types[instr.type_idx]

      # Pop the table index from the stack (reinterpret i32 bits as u32)
      table_elem_idx = @operand_stack.pop_i32.unsafe_as(UInt32)

      # Get the function reference from the table.
      #
      # IMPORTANT: `call_indirect`'s `table_idx` is a module-indexed table index.
      # When multiple module instances share a Store (as in the conformance runner),
      # we must resolve that module table index through the instance address space.
      table_addr = if (table_addrs = @table_addrs)
                     raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
                     table_addrs[instr.table_idx]
                   else
                     instr.table_idx
                   end

      table = @store.table(table_addr)
      func_idx = begin
        table.get(table_elem_idx)
      rescue Error::InvalidTableIndex
        # Per spec, an out-of-bounds table element index for call_indirect traps with "undefined element".
        raise Error::UninitializedElement.new(table_elem_idx)
      end

      # Check if element is null (uninitialized)
      raise Error::UninitializedElement.new(table_elem_idx) if func_idx.nil?

      # Get the function
      func = @store.function(func_idx)

      # Verify the function type matches the expected type
      unless func.type == expected_type
        raise Error::IndirectCallTypeMismatch.new
      end

      # Pop arguments
      args = [] of Value
      func.type.params.types.size.times do
        args.unshift(@operand_stack.pop)
      end

      # Invoke function (same as regular call)
      results = case func
                when Store::WasmFunction
                  # Save current state - each function invocation has its own control stack,
                  # locals, pc, and branch state per the WASM spec.
                  saved_locals = @locals
                  saved_pc = @pc
                  saved_branch = @branch_depth
                  saved_control_stack = @control_stack

                  # Create a fresh control stack for the nested call
                  @control_stack = ControlStack.new

                  # Execute the function
                  function_results = execute_function(func, args)

                  # Restore state
                  @locals = saved_locals
                  @pc = saved_pc
                  @branch_depth = saved_branch
                  @control_stack = saved_control_stack

                  function_results
                when Store::HostFunction
                  func.invoke(args)
                else
                  raise "Unknown function type"
                end

      # Push results
      results.each { |r| @operand_stack.push(r) }
    end

    # Resolve an effective memory address (supports both memory32 and memory64)
    private def pop_memory_addr(memory : Memory, offset : UInt64, access_size : UInt32) : UInt32
      if memory.memory64?
        base_u64 = @operand_stack.pop_i64.unsafe_as(UInt64)
        addr64 = base_u64 &+ offset
        if addr64 < base_u64 || addr64 > UInt32::MAX.to_u64
          raise Error::MemoryAccessOutOfBounds.new(UInt32::MAX, access_size, memory.byte_size.to_u32)
        end
        addr64.to_u32
      else
        base_u32 = @operand_stack.pop_i32.unsafe_as(UInt32)
        addr64 = base_u32.to_u64 + offset
        if addr64 > UInt32::MAX.to_u64
          raise Error::MemoryAccessOutOfBounds.new(addr64.to_u32!, access_size, memory.byte_size.to_u32)
        end
        addr64.to_u32
      end
    end

    # Execute memory instruction (supports multi-memory and memory64)
    private def execute_memory(instr : AST::MemoryInstruction) : Nil
      memory_addrs = @memory_addrs || raise Error::InvalidMemoryIndex.new(instr.memarg.mem_idx)
      raise Error::InvalidMemoryIndex.new(instr.memarg.mem_idx) if instr.memarg.mem_idx >= memory_addrs.size
      memory = @store.memory(memory_addrs[instr.memarg.mem_idx])
      offset = instr.memarg.offset

      case instr.opcode
      when .i32_load?
        addr = pop_memory_addr(memory, offset, 4_u32)
        @operand_stack.push(Value.i32(memory.read_i32(addr)))
      when .i32_load8_s?
        addr = pop_memory_addr(memory, offset, 1_u32)
        @operand_stack.push(Value.i32(memory.read_i32_8s(addr)))
      when .i32_load8_u?
        addr = pop_memory_addr(memory, offset, 1_u32)
        @operand_stack.push(Value.i32(memory.read_i32_8u(addr)))
      when .i32_load16_s?
        addr = pop_memory_addr(memory, offset, 2_u32)
        @operand_stack.push(Value.i32(memory.read_i32_16s(addr)))
      when .i32_load16_u?
        addr = pop_memory_addr(memory, offset, 2_u32)
        @operand_stack.push(Value.i32(memory.read_i32_16u(addr)))
      when .i32_store?
        value = @operand_stack.pop_i32
        addr = pop_memory_addr(memory, offset, 4_u32)
        memory.write_i32(addr, value)
      when .i32_store8?
        value = @operand_stack.pop_i32
        addr = pop_memory_addr(memory, offset, 1_u32)
        memory.write_i32_8(addr, value)
      when .i32_store16?
        value = @operand_stack.pop_i32
        addr = pop_memory_addr(memory, offset, 2_u32)
        memory.write_i32_16(addr, value)
      when .i64_load?
        addr = pop_memory_addr(memory, offset, 8_u32)
        @operand_stack.push(Value.i64(memory.read_i64(addr)))
      when .i64_load8_s?
        addr = pop_memory_addr(memory, offset, 1_u32)
        @operand_stack.push(Value.i64(memory.read_i64_8s(addr)))
      when .i64_load8_u?
        addr = pop_memory_addr(memory, offset, 1_u32)
        @operand_stack.push(Value.i64(memory.read_i64_8u(addr)))
      when .i64_load16_s?
        addr = pop_memory_addr(memory, offset, 2_u32)
        @operand_stack.push(Value.i64(memory.read_i64_16s(addr)))
      when .i64_load16_u?
        addr = pop_memory_addr(memory, offset, 2_u32)
        @operand_stack.push(Value.i64(memory.read_i64_16u(addr)))
      when .i64_load32_s?
        addr = pop_memory_addr(memory, offset, 4_u32)
        @operand_stack.push(Value.i64(memory.read_i64_32s(addr)))
      when .i64_load32_u?
        addr = pop_memory_addr(memory, offset, 4_u32)
        @operand_stack.push(Value.i64(memory.read_i64_32u(addr)))
      when .i64_store?
        value = @operand_stack.pop_i64
        addr = pop_memory_addr(memory, offset, 8_u32)
        memory.write_i64(addr, value)
      when .i64_store8?
        value = @operand_stack.pop_i64
        addr = pop_memory_addr(memory, offset, 1_u32)
        memory.write_i64_8(addr, value)
      when .i64_store16?
        value = @operand_stack.pop_i64
        addr = pop_memory_addr(memory, offset, 2_u32)
        memory.write_i64_16(addr, value)
      when .i64_store32?
        value = @operand_stack.pop_i64
        addr = pop_memory_addr(memory, offset, 4_u32)
        memory.write_i64_32(addr, value)
      when .f32_load?
        addr = pop_memory_addr(memory, offset, 4_u32)
        @operand_stack.push(Value.f32(memory.read_f32(addr)))
      when .f32_store?
        value = @operand_stack.pop_f32
        addr = pop_memory_addr(memory, offset, 4_u32)
        memory.write_f32(addr, value)
      when .f64_load?
        addr = pop_memory_addr(memory, offset, 8_u32)
        @operand_stack.push(Value.f64(memory.read_f64(addr)))
      when .f64_store?
        value = @operand_stack.pop_f64
        addr = pop_memory_addr(memory, offset, 8_u32)
        memory.write_f64(addr, value)
      else
        raise "Unimplemented memory instruction: #{instr.opcode}"
      end
    end

    # Executes `memory.size` and `memory.grow` instructions (supporting multi-memory and `memory64`).
    #
    # For `memory.size`, pushes the current page count (`i32` or `i64` for `memory64`).
    # For `memory.grow`, pops the requested page delta, checks `ExecutionLimits#max_memory_pages`,
    # attempts to grow the memory, and pushes the previous page count or `-1` on failure.
    #
    # Parameters:
    # - `instr`: The `AST::MemorySizeGrowInstruction` to execute
    #
    # Raises `Error::InvalidMemoryIndex` if `instr.mem_idx` is out of bounds.
    def execute_memory_size_grow(instr : AST::MemorySizeGrowInstruction) : Nil
      memory_addrs = @memory_addrs || raise Error::InvalidMemoryIndex.new(instr.mem_idx)
      raise Error::InvalidMemoryIndex.new(instr.mem_idx) if instr.mem_idx >= memory_addrs.size
      mem_addr = memory_addrs[instr.mem_idx]
      memory = @store.memory(mem_addr)

      case instr.opcode
      when .memory_size?
        if memory.memory64?
          @operand_stack.push(Value.i64(memory.size64.to_i64))
        else
          @operand_stack.push(Value.i32(memory.size.to_i32))
        end
      when .memory_grow?
        if memory.memory64?
          delta = @operand_stack.pop_i64.unsafe_as(UInt64)
          if max_pages = @limits.max_memory_pages
            if delta > max_pages.to_u64 || memory.size64 + delta > max_pages.to_u64
              @operand_stack.push(Value.i64(-1_i64))
              return
            end
          end
          old_size = memory.grow64(delta)
          @operand_stack.push(Value.i64(old_size))
        else
          delta = @operand_stack.pop_i32.unsafe_as(UInt32)
          new_size = memory.size.to_u64 + delta.to_u64
          if max_pages = @limits.max_memory_pages
            if new_size > max_pages.to_u64
              @operand_stack.push(Value.i32(-1))
              return
            end
          end
          old_size = memory.grow(delta)
          @operand_stack.push(Value.i32(old_size))
        end
      else
        raise "Unknown memory size/grow opcode: #{instr.opcode}"
      end
    end

    # Execute ref.null - push a null reference of the given type
    private def execute_ref_null(instr : AST::RefNullInstruction) : Nil
      case instr.ref_type
      when .func_ref?
        @operand_stack.push(Value.func_ref(nil))
      when .extern_ref?
        @operand_stack.push(Value.extern_ref(nil))
      else
        raise "Invalid reference type for ref.null: #{instr.ref_type}"
      end
    end

    # Execute ref.func - push a function reference
    private def execute_ref_func(instr : AST::RefFuncInstruction) : Nil
      # Push a reference to the function at the given index.
      # The instruction contains a module-local function index, but we need to
      # convert it to a store function address for use with call_indirect.
      func_addr = if (function_addrs = @function_addrs)
                    raise Error::InvalidFunctionIndex.new(instr.func_idx) if instr.func_idx >= function_addrs.size
                    function_addrs[instr.func_idx]
                  else
                    instr.func_idx
                  end
      @operand_stack.push(Value.func_ref(func_addr))
    end

    # Execute table instructions (table.get, table.set)
    private def execute_table(instr : AST::TableInstruction) : Nil
      # Resolve table index through instance address space if available
      table_addr = if (table_addrs = @table_addrs)
                     raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
                     table_addrs[instr.table_idx]
                   else
                     instr.table_idx
                   end
      table = @store.table(table_addr)

      case instr.opcode
      when .table_get?
        # Pop index, get element, push reference
        # Note: index is treated as unsigned per WASM spec
        index = @operand_stack.pop_i32.unsafe_as(UInt32)
        elem = table.get(index)

        # Create the appropriate reference type based on table element type
        if table.table_type.elem_type.func_ref?
          @operand_stack.push(Value.func_ref(elem))
        else
          @operand_stack.push(Value.extern_ref(elem))
        end
      when .table_set?
        # Pop reference value and index, set element
        val = @operand_stack.pop
        # Note: index is treated as unsigned per WASM spec
        index = @operand_stack.pop_i32.unsafe_as(UInt32)

        # Extract the reference index, checking type matches table element type
        ref_idx = if table.table_type.elem_type.func_ref?
                    raise Error::TypeMismatch.new("funcref", val.kind.to_s) unless val.kind.func_ref?
                    val.as_func_ref
                  else
                    raise Error::TypeMismatch.new("externref", val.kind.to_s) unless val.kind.extern_ref?
                    val.as_extern_ref
                  end

        table.set(index, ref_idx)
      else
        raise "Unknown table opcode: #{instr.opcode}"
      end
    end

    # Executes `0xFC`-prefixed saturating float-to-integer truncation instructions
    # (`i32.trunc_sat_f32_s/u`, `i32.trunc_sat_f64_s/u`, `i64.trunc_sat_f32_s/u`,
    # `i64.trunc_sat_f64_s/u`).
    #
    # Pops a floating-point value from the operand stack and pushes the saturated integer
    # result (`0` for `NaN`, clamped to target min/max on overflow) without trapping.
    #
    # Parameters:
    # - `instr`: The `AST::FcInstruction` to execute
    def execute_fc(instr : AST::FcInstruction) : Nil
      case instr.fc_opcode
      when .i32_trunc_sat_f32_s?
        val = @operand_stack.pop_f32
        # Use explicit float bounds since Int32::MAX.to_f32 rounds up
        truncated = val.nan? ? 0_f32 : val.trunc.clamp(-2147483648_f32, 2147483647_f32)
        result = truncated >= 2147483648_f32 ? Int32::MAX : truncated.to_i32!
        @operand_stack.push(Value.i32(result))
      when .i32_trunc_sat_f32_u?
        val = @operand_stack.pop_f32
        # Use explicit float bounds; saturate to max if >= 2^32
        truncated = val.nan? || val < 0 ? 0_f32 : val.trunc.clamp(0_f32, 4294967295_f32)
        result = truncated >= 4294967296_f32 ? UInt32::MAX : truncated.to_u32!
        @operand_stack.push(Value.i32(result.unsafe_as(Int32)))
      when .i32_trunc_sat_f64_s?
        val = @operand_stack.pop_f64
        # f64 can represent Int32::MIN and MAX exactly
        truncated = val.nan? ? 0_f64 : val.trunc.clamp(-2147483648_f64, 2147483647_f64)
        @operand_stack.push(Value.i32(truncated.to_i32!))
      when .i32_trunc_sat_f64_u?
        val = @operand_stack.pop_f64
        # f64 can represent UInt32::MAX exactly
        truncated = val.nan? || val < 0 ? 0_f64 : val.trunc.clamp(0_f64, 4294967295_f64)
        @operand_stack.push(Value.i32(truncated.to_u32!.unsafe_as(Int32)))
      when .i64_trunc_sat_f32_s?
        val = @operand_stack.pop_f32
        # Convert to f64 for precise bounds checking; Int64::MAX can't be represented in f32
        truncated = val.nan? ? 0_f64 : val.trunc.to_f64.clamp(-9223372036854775808_f64, 9223372036854775807_f64)
        result = truncated >= 9223372036854775808_f64 ? Int64::MAX : truncated.to_i64!
        @operand_stack.push(Value.i64(result))
      when .i64_trunc_sat_f32_u?
        val = @operand_stack.pop_f32
        # Convert to f64 for precise bounds checking
        truncated = val.nan? || val < 0 ? 0_f64 : val.trunc.to_f64
        result = truncated >= 18446744073709551616_f64 ? UInt64::MAX : truncated.to_u64!
        @operand_stack.push(Value.i64(result.unsafe_as(Int64)))
      when .i64_trunc_sat_f64_s?
        val = @operand_stack.pop_f64
        # Int64::MAX.to_f64 rounds up, so handle saturation explicitly
        truncated = val.nan? ? 0_f64 : val.trunc.clamp(-9223372036854775808_f64, 9223372036854775807_f64)
        result = truncated >= 9223372036854775808_f64 ? Int64::MAX : truncated.to_i64!
        @operand_stack.push(Value.i64(result))
      when .i64_trunc_sat_f64_u?
        val = @operand_stack.pop_f64
        # UInt64::MAX.to_f64 rounds up, so handle saturation explicitly
        truncated = val.nan? || val < 0 ? 0_f64 : val.trunc
        result = truncated >= 18446744073709551616_f64 ? UInt64::MAX : truncated.to_u64!
        @operand_stack.push(Value.i64(result.unsafe_as(Int64)))
      else
        raise "Unimplemented FC opcode: #{instr.fc_opcode}"
      end
    end

    # Executes the bulk-memory `memory.init` instruction.
    #
    # Pops byte length `n`, source offset `s`, and destination address `d` from the operand
    # stack and copies `n` bytes from passive data segment `instr.data_idx` into memory
    # `instr.mem_idx`.
    #
    # Parameters:
    # - `instr`: The `AST::MemoryInitInstruction` specifying target memory and data segment
    #
    # Raises `Error::MemoryAccessOutOfBounds` if the source or destination range is out of bounds,
    # or raises if the data segment has already been dropped.
    def execute_memory_init(instr : AST::MemoryInitInstruction) : Nil
      n = @operand_stack.pop_i32.to_u32
      s = @operand_stack.pop_i32.to_u32
      d = @operand_stack.pop_i32.to_u32

      memory = @store.memory(instr.mem_idx)
      data_segment = @store.data_segment(instr.data_idx)

      raise "Data segment has been dropped" if data_segment.nil?

      # Check bounds
      if s + n > data_segment.size || d + n > memory.byte_size
        raise Error::MemoryAccessOutOfBounds.new(d, n, memory.byte_size.to_u32)
      end

      # Copy from data segment to memory
      n.times do |i|
        memory.write_byte(d + i, data_segment[s + i])
      end
    end

    # Executes the bulk-memory `data.drop` instruction, releasing the passive data segment
    # at `instr.data_idx` in the store.
    #
    # Parameters:
    # - `instr`: The `AST::DataDropInstruction` specifying the data segment index
    def execute_data_drop(instr : AST::DataDropInstruction) : Nil
      @store.drop_data_segment(instr.data_idx)
    end

    # Executes the bulk-memory `memory.copy` instruction with overlap-safe semantics.
    #
    # Pops byte count `n`, source offset `s`, and destination offset `d` from the operand
    # stack and copies `n` bytes from `instr.src_mem` to `instr.dest_mem`.
    #
    # Parameters:
    # - `instr`: The `AST::MemoryCopyInstruction` specifying source and destination memories
    #
    # Raises `Error::MemoryAccessOutOfBounds` if either range exceeds its memory's byte size.
    def execute_memory_copy(instr : AST::MemoryCopyInstruction) : Nil
      n = @operand_stack.pop_i32.to_u32
      s = @operand_stack.pop_i32.to_u32
      d = @operand_stack.pop_i32.to_u32

      src_memory = @store.memory(instr.src_mem)
      dest_memory = @store.memory(instr.dest_mem)

      # Check bounds
      if s + n > src_memory.byte_size || d + n > dest_memory.byte_size
        raise Error::MemoryAccessOutOfBounds.new(d, n, dest_memory.byte_size.to_u32)
      end

      # Handle overlapping regions correctly
      if d <= s
        # Copy forward
        n.times do |i|
          byte = src_memory.read_byte(s + i)
          dest_memory.write_byte(d + i, byte)
        end
      else
        # Copy backward to handle overlap
        n.times do |i|
          offset = n - 1 - i
          byte = src_memory.read_byte(s + offset)
          dest_memory.write_byte(d + offset, byte)
        end
      end
    end

    # Executes the bulk-memory `memory.fill` instruction.
    #
    # Pops byte count `n`, fill byte `val`, and destination offset `d` from the operand stack
    # and writes `val` to `n` consecutive bytes in `instr.mem_idx`.
    #
    # Parameters:
    # - `instr`: The `AST::MemoryFillInstruction` specifying the target memory
    #
    # Raises `Error::MemoryAccessOutOfBounds` if `d + n` exceeds the memory's byte size.
    def execute_memory_fill(instr : AST::MemoryFillInstruction) : Nil
      n = @operand_stack.pop_i32.to_u32
      val = @operand_stack.pop_i32.to_u8
      d = @operand_stack.pop_i32.to_u32

      memory = @store.memory(instr.mem_idx)

      # Check bounds
      if d + n > memory.byte_size
        raise Error::MemoryAccessOutOfBounds.new(d, n, memory.byte_size.to_u32)
      end

      # Fill memory
      n.times do |i|
        memory.write_byte(d + i, val)
      end
    end

    # Executes the reference-types `table.init` instruction.
    #
    # Pops count `n`, source offset `s`, and destination index `d` from the operand stack
    # and copies `n` elements from element segment `instr.elem_idx` into table `instr.table_idx`.
    #
    # Parameters:
    # - `instr`: The `AST::TableInitInstruction` specifying target table and element segment
    #
    # Raises `Error::InvalidTableIndex` if the table index is invalid, or raises on dropped
    # segment or out-of-bounds access.
    def execute_table_init(instr : AST::TableInitInstruction) : Nil
      n = @operand_stack.pop_i32.to_u32
      s = @operand_stack.pop_i32.to_u32
      d = @operand_stack.pop_i32.to_u32

      # Resolve table index through instance address space if available
      table_addr = if (table_addrs = @table_addrs)
                     raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
                     table_addrs[instr.table_idx]
                   else
                     instr.table_idx
                   end
      table = @store.table(table_addr)
      elem_segment = @store.elem_segment(instr.elem_idx)

      raise "Element segment has been dropped" if elem_segment.nil?

      # Check bounds
      if s + n > elem_segment.size || d + n > table.size
        raise "Out of bounds table access"
      end

      # Copy from element segment to table
      n.times do |i|
        table.set(d + i, elem_segment[s + i])
      end
    end

    # Executes the `elem.drop` instruction, releasing the passive element segment
    # at `instr.elem_idx` in the store.
    #
    # Parameters:
    # - `instr`: The `AST::ElemDropInstruction` specifying the element segment index
    def execute_elem_drop(instr : AST::ElemDropInstruction) : Nil
      @store.drop_elem_segment(instr.elem_idx)
    end

    # Executes the `table.copy` instruction with overlap-safe semantics.
    #
    # Pops element count `n`, source index `s`, and destination index `d` from the operand
    # stack and copies `n` elements from `instr.src_table` to `instr.dest_table`.
    #
    # Parameters:
    # - `instr`: The `AST::TableCopyInstruction` specifying source and destination tables
    #
    # Raises `Error::InvalidTableIndex` if either table index is invalid, or raises on
    # out-of-bounds table access.
    def execute_table_copy(instr : AST::TableCopyInstruction) : Nil
      n = @operand_stack.pop_i32.to_u32
      s = @operand_stack.pop_i32.to_u32
      d = @operand_stack.pop_i32.to_u32

      # Resolve table indices through instance address space if available
      src_addr = if (table_addrs = @table_addrs)
                   raise Error::InvalidTableIndex.new(instr.src_table) if instr.src_table >= table_addrs.size
                   table_addrs[instr.src_table]
                 else
                   instr.src_table
                 end
      dest_addr = if (table_addrs = @table_addrs)
                    raise Error::InvalidTableIndex.new(instr.dest_table) if instr.dest_table >= table_addrs.size
                    table_addrs[instr.dest_table]
                  else
                    instr.dest_table
                  end
      src_table = @store.table(src_addr)
      dest_table = @store.table(dest_addr)

      # Check bounds
      if s + n > src_table.size || d + n > dest_table.size
        raise "Out of bounds table access"
      end

      # Handle overlapping regions correctly (when same table)
      if instr.src_table == instr.dest_table && d <= s
        # Copy forward
        n.times do |i|
          val = src_table.get(s + i)
          dest_table.set(d + i, val)
        end
      else
        # Copy backward to handle overlap
        n.times do |i|
          offset = n - 1 - i
          val = src_table.get(s + offset)
          dest_table.set(d + offset, val)
        end
      end
    end

    # Executes the `table.grow` instruction.
    #
    # Pops growth `delta` (`i32`, treated as unsigned) and initial reference `val` from the
    # operand stack, checks `ExecutionLimits#max_table_elements`, grows `instr.table_idx`,
    # and pushes the previous table size (or `-1` on failure).
    #
    # Parameters:
    # - `instr`: The `AST::TableGrowInstruction` specifying the target table
    #
    # Raises `Error::InvalidTableIndex` if the table index is invalid, or `Error::TypeMismatch`
    # if `val` does not match the table's element type.
    def execute_table_grow_instr(instr : AST::TableGrowInstruction) : Nil
      # The delta is an i32 but treated as unsigned per WASM spec
      delta = @operand_stack.pop_i32.unsafe_as(UInt32)
      val = @operand_stack.pop

      # Resolve table index through instance address space if available
      table_addr = if (table_addrs = @table_addrs)
                     raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
                     table_addrs[instr.table_idx]
                   else
                     instr.table_idx
                   end
      table = @store.table(table_addr)

      # Use checked addition - if overflow, the grow fails
      new_size = begin
        table.size + delta
      rescue OverflowError
        # Overflow means the requested size is too large
        @operand_stack.push(Value.i32(-1))
        return
      end

      # Check table size limit
      if max_elements = @limits.max_table_elements
        if new_size > max_elements
          # Return -1 to indicate failure (as per WASM spec)
          @operand_stack.push(Value.i32(-1))
          return
        end
      end

      # Extract nullable ref index from value, checking type matches table element type
      init_val = if table.table_type.elem_type.func_ref?
                   raise Error::TypeMismatch.new("funcref", val.kind.to_s) unless val.kind.func_ref?
                   val.as_func_ref
                 else
                   raise Error::TypeMismatch.new("externref", val.kind.to_s) unless val.kind.extern_ref?
                   val.as_extern_ref
                 end

      result = table.grow(delta, init_val)
      @operand_stack.push(Value.i32(result))
    end

    # Executes the `table.size` instruction, pushing the current element count of
    # `instr.table_idx` onto the operand stack as an `i32`.
    #
    # Parameters:
    # - `instr`: The `AST::TableSizeInstruction` specifying the target table
    #
    # Raises `Error::InvalidTableIndex` if the table index is invalid.
    def execute_table_size_instr(instr : AST::TableSizeInstruction) : Nil
      # Resolve table index through instance address space if available
      table_addr = if (table_addrs = @table_addrs)
                     raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
                     table_addrs[instr.table_idx]
                   else
                     instr.table_idx
                   end
      table = @store.table(table_addr)
      @operand_stack.push(Value.i32(table.size.to_i32))
    end

    # Executes the `table.fill` instruction.
    #
    # Pops count `n`, fill reference `val`, and starting index `i` from the operand stack
    # and fills `n` consecutive slots in `instr.table_idx` with `val`.
    #
    # Parameters:
    # - `instr`: The `AST::TableFillInstruction` specifying the target table
    #
    # Raises `Error::InvalidTableIndex` if the table index is invalid, `Error::TypeMismatch`
    # if `val` does not match the table's element type, or raises on out-of-bounds access.
    def execute_table_fill_instr(instr : AST::TableFillInstruction) : Nil
      n = @operand_stack.pop_i32.to_u32
      val = @operand_stack.pop
      i = @operand_stack.pop_i32.to_u32

      # Resolve table index through instance address space if available
      table_addr = if (table_addrs = @table_addrs)
                     raise Error::InvalidTableIndex.new(instr.table_idx) if instr.table_idx >= table_addrs.size
                     table_addrs[instr.table_idx]
                   else
                     instr.table_idx
                   end
      table = @store.table(table_addr)

      # Extract nullable ref index from value, checking type matches table element type
      fill_val = if table.table_type.elem_type.func_ref?
                   raise Error::TypeMismatch.new("funcref", val.kind.to_s) unless val.kind.func_ref?
                   val.as_func_ref
                 else
                   raise Error::TypeMismatch.new("externref", val.kind.to_s) unless val.kind.extern_ref?
                   val.as_extern_ref
                 end

      # Check bounds
      if i + n > table.size
        raise "Out of bounds table access"
      end

      # Fill table
      n.times do |idx|
        table.set(i + idx, fill_val)
      end
    end

    # Get default value for a type
    private def default_value(type : Types::ValueType) : Value
      case type
      when .i32?                           then Value.i32(0)
      when .i64?                           then Value.i64(0_i64)
      when .f32?                           then Value.f32(0_f32)
      when .f64?                           then Value.f64(0_f64)
      when .v128?                          then Value.v128(V128.zero)
      when .func_ref?, .null_func_ref?     then Value.func_ref(nil)
      when .extern_ref?, .null_extern_ref? then Value.extern_ref(nil)
      when .exn_ref?, .null_exn_ref?       then Value.exn_ref(nil)
      when .i31_ref?                       then Value.i31_ref(nil)
      when .struct_ref?                    then Value.struct_ref(nil)
      when .array_ref?                     then Value.array_ref(nil)
      when .any_ref?, .eq_ref?, .null_ref?, .typed_ref?, .typed_ref_null?
        Value.null_ref
      else
        raise "Unknown value type: #{type}"
      end
    end
  end
end
