require "logit"

# Core WebAssembly runtime types for module instantiation and invocation.
#
# ```
# store = Awsm::Runtime::Store.new
# linker = Awsm::Runtime::Linker.new
# instance = Awsm::Runtime::ModuleInstance.new(store, wasm_module, linker)
# ```
module Awsm::Runtime
  # Represents an instantiated WebAssembly module.
  #
  # A `ModuleInstance` is created by instantiating a parsed WebAssembly module with
  # a linker that provides imports. The instantiation process:
  # 1. Adds module types to the store
  # 2. Resolves and validates imports
  # 3. Instantiates functions, tables, memories, and globals
  # 4. Processes exports
  # 5. Initializes data and element segments
  # 6. Executes the start function (if present)
  #
  # After instantiation, exported functions can be called by name.
  #
  # ## Example
  #
  # ```
  # store = Awsm::Runtime::Store.new
  # linker = Awsm::Runtime::Linker.new
  #
  # # Add imports
  # linker.define_func_i32("env", "log") { |x| puts x }
  #
  # # Instantiate module
  # instance = Awsm::Runtime::ModuleInstance.new(store, wasm_module, linker)
  #
  # # Call exported function
  # results = instance.call("add", [Awsm::Value.i32(2), Awsm::Value.i32(3)])
  # ```
  class ModuleInstance
    # The store containing all runtime instances
    getter store : Store

    # The parsed module AST
    getter module : AST::Module

    # Address arrays mapping module indices to store addresses
    getter function_addrs : Array(UInt32)
    getter table_addrs : Array(UInt32)
    getter memory_addrs : Array(UInt32)
    getter global_addrs : Array(UInt32)
    getter tag_addrs : Array(UInt32)

    # Execution limits for this instance
    getter limits : ExecutionLimits

    @exports : Hash(String, Export)
    @jit_func_table : Slice(Pointer(Void))? = nil
    @jit_func_sigs : Array({Int32, Int32})? = nil
    @jit_table_ready : Bool = false

    # Represents the kind of an exported WebAssembly item.
    #
    # ```
    # kind = Awsm::Runtime::ModuleInstance::ExportKind::Function
    # kind.function? # => true
    # ```
    enum ExportKind
      Function
      Table
      Memory
      Global
    end

    # Represents an exported item from an instantiated WebAssembly module.
    #
    # ```
    # export = Awsm::Runtime::ModuleInstance::Export.new(
    #   Awsm::Runtime::ModuleInstance::ExportKind::Function,
    #   0_u32
    # )
    # export.kind.function? # => true
    # ```
    struct Export
      # The kind of export (function, table, memory, or global)
      getter kind : ExportKind

      # The index of the exported item in the module's address space
      getter index : UInt32

      # Creates a new export.
      #
      # Parameters:
      # - `kind`: The kind of export
      # - `index`: The index of the exported item
      def initialize(@kind, @index)
      end
    end

    # Instantiates a WebAssembly module.
    #
    # This constructor performs the complete module instantiation process, including
    # resolving imports, creating runtime instances, initializing memory and tables,
    # and executing the start function if present.
    #
    # Parameters:
    # - `store`: The store to add runtime instances to
    # - `module`: The parsed module AST
    # - `linker`: The linker providing import resolution
    # - `limits`: Execution limits for this instance (default: ExecutionLimits.default)
    #
    # Raises `ImportError` if required imports are not found or have incorrect types.
    # Raises `ValidationError` if the module fails validation during instantiation.
    def initialize(@store : Store, @module : AST::Module, linker : Linker,
                   @limits : ExecutionLimits = ExecutionLimits.default)
      @function_addrs = [] of UInt32
      @table_addrs = [] of UInt32
      @memory_addrs = [] of UInt32
      @global_addrs = [] of UInt32
      @tag_addrs = [] of UInt32
      @exports = {} of String => Export

      # Add module types to store
      instantiate_types

      # Instantiate imports
      instantiate_imports(linker)

      # Instantiate defined functions
      instantiate_functions

      # Instantiate tables
      instantiate_tables

      # Instantiate memories
      instantiate_memories

      # Instantiate globals
      instantiate_globals

      # Fill tables, which may refer to globals
      initialize_tables

      # Instantiate tags (Wasm 3.0 Exception Handling)
      instantiate_tags

      # Process exports
      process_exports

      # Initialize data segments
      initialize_data

      # Initialize element segments
      initialize_elements

      # Run start function if present
      run_start if @module.start
    end

    private def instantiate_types
      @module.types.each do |type|
        type.func_type?.try { |func_type| @store.add_type(func_type) }
      end
    end

    private def instantiate_tags
      @module.tags.each do |tag_type|
        func_type = @module.types.func_type(tag_type.type_idx)
        @tag_addrs << @store.add_tag(TagInstance.new(func_type))
      end
    end

    private def instantiate_imports(linker : Linker)
      return if @module.imports.empty?
      @module.imports.each do |import|
        import_value = linker.get(import.module_name, import.name)
        unless import_value
          raise Error::ImportError.new(import.module_name, import.name, "not found in linker")
        end

        case import.kind
        when .function?
          unless import_value.is_a?(Store::FunctionInstance)
            raise Error::ImportError.new(import.module_name, import.name, "expected function, got #{import_value.class}")
          end
          @function_addrs << @store.add_function(import_value)
        when .table?
          unless import_value.is_a?(Store::TableInstance)
            raise Error::ImportError.new(import.module_name, import.name, "expected table, got #{import_value.class}")
          end
          @table_addrs << @store.add_table(import_value)
        when .memory?
          unless import_value.is_a?(Memory)
            raise Error::ImportError.new(import.module_name, import.name, "expected memory, got #{import_value.class}")
          end
          @memory_addrs << @store.add_memory(import_value)
        when .global?
          unless import_value.is_a?(Store::GlobalInstance)
            raise Error::ImportError.new(import.module_name, import.name, "expected global, got #{import_value.class}")
          end
          @global_addrs << @store.add_global(import_value)
        end
      end
    end

    private def instantiate_functions
      # Build a mapping of defined function indices to export names
      # (function index in exports is the full index including imports)
      import_count = @module.imports.count { |imp| imp.kind.function? }
      func_names = {} of UInt32 => String
      @module.exports.each do |exp|
        if exp.kind.function? && exp.index >= import_count
          local_idx = exp.index - import_count
          func_names[local_idx.to_u32] = exp.name
        end
      end

      @module.functions.each_with_index do |func, idx|
        func_type = @module.types.func_type(func.type_idx)
        name = func_names[idx.to_u32]?
        wasm_func = Store::WasmFunction.new(func_type, func, name)
        wasm_func.owner = self
        wasm_func.module_func_idx = (import_count + idx).to_u32
        @function_addrs << @store.add_function(wasm_func)
      end
    end

    private def instantiate_tables
      @module.tables.each do |definition|
        table = Store::TableInstance.new(definition.table_type)
        @table_addrs << @store.add_table(table)
      end
    end

    private def instantiate_memories
      @module.memories.each do |mem_type|
        memory = Memory.new(mem_type.limits)
        @memory_addrs << @store.add_memory(memory)
      end
    end

    private def instantiate_globals
      return if @module.globals.empty?
      executor = Executor.new(@store)
      executor.set_instance_addrs(memory_addrs: @memory_addrs, table_addrs: @table_addrs, function_addrs: @function_addrs, current_module: @module)

      @module.globals.each do |global|
        # Evaluate initializer expression
        executor.operand_stack.clear
        executor.control_stack.clear
        executor.execute_function_body(global.init)

        initial_value = executor.operand_stack.pop
        global_inst = Store::GlobalInstance.new(global.global_type, initial_value)
        @global_addrs << @store.add_global(global_inst)
      end
    end

    # Fills the module's own tables with the value of their initializers.
    private def initialize_tables
      return unless @module.tables.any?(&.init)
      executor = Executor.new(@store)
      executor.set_instance_addrs(memory_addrs: @memory_addrs, table_addrs: @table_addrs, function_addrs: @function_addrs, current_module: @module)

      first = @table_addrs.size - @module.tables.size
      @module.tables.each_with_index do |definition, index|
        next unless init = definition.init
        executor.execute_function_body(init)
        value = executor.operand_stack.pop
        element = case value.kind
                  when .func_ref?   then value.as_func_ref
                  when .extern_ref? then value.as_extern_ref
                  else
                    raise Error::RuntimeError.new("Tables of #{definition.table_type.elem_type} are not supported")
                  end
        table = @store.table(@table_addrs[first + index])
        table.size.times { |position| table.set(position, element) }
      end
    end

    private def process_exports
      @module.exports.each do |exp|
        kind = case exp.kind
               when .function? then ExportKind::Function
               when .table?    then ExportKind::Table
               when .memory?   then ExportKind::Memory
               when .global?   then ExportKind::Global
               else                 raise "Unknown export kind"
               end

        @exports[exp.name] = Export.new(kind, exp.index)
      end
    end

    private def initialize_data
      return unless @module.data.any?(&.mode.active?)
      # Initialize active data segments
      # Passive segments are stored for later use with memory.init instruction
      executor = Executor.new(@store)
      executor.set_instance_addrs(memory_addrs: @memory_addrs, table_addrs: @table_addrs, function_addrs: @function_addrs, current_module: @module)

      @module.data.each do |data|
        next unless data.mode.active?

        # Get the memory instance
        mem_idx = data.mem_idx || 0_u32
        raise Error::ValidationError.new("Data segment memory index out of bounds") if mem_idx >= @memory_addrs.size

        memory = @store.memory(@memory_addrs[mem_idx])

        # Evaluate the offset expression to get the base address
        offset_expr = data.offset.not_nil!
        executor.execute_function_body(offset_expr)
        offset_value = executor.operand_stack.pop
        offset = offset_value.as_i32.to_u32

        # Write the data to memory
        memory.write(offset, data.init)
      end
    end

    private def initialize_elements
      return unless @module.elements.any?(&.mode.active?)
      # Initialize active element segments
      # Passive and declarative segments are stored for later use
      executor = Executor.new(@store)
      executor.set_instance_addrs(memory_addrs: @memory_addrs, table_addrs: @table_addrs, function_addrs: @function_addrs, current_module: @module)

      @module.elements.each do |elem|
        next unless elem.mode.active?

        # Get the table instance
        table_idx = elem.table_idx || 0_u32
        raise Error::ValidationError.new("Element segment table index out of bounds") if table_idx >= @table_addrs.size

        table = @store.table(@table_addrs[table_idx])

        # Evaluate the offset expression to get the base index
        offset_expr = elem.offset.not_nil!
        executor.execute_function_body(offset_expr)
        offset_value = executor.operand_stack.pop
        offset = offset_value.as_i32.to_u32

        # Evaluate each init expression and store in table
        elem.init.each_with_index do |init_expr, i|
          executor.execute_function_body(init_expr)
          value = executor.operand_stack.pop

          # Get the function index from the value
          func_idx = case value.kind
                     when .func_ref?
                       value.as_func_ref
                     else
                       raise Error::TypeMismatch.new("funcref", value.kind.to_s)
                     end

          # Store in table
          table.set(offset + i, func_idx)
        end
      end
    end

    private def run_start
      # Run the start function if present
      # The start function takes no parameters and returns no values
      start_idx = @module.start
      return unless start_idx

      # The start index is in the module's function index space
      # Call it with no arguments
      call_by_index(start_idx, [] of Value)
    end

    # Calls an exported function by name.
    #
    # This is the primary method for invoking WebAssembly functions from the host.
    #
    # Parameters:
    # - `name`: The name of the exported function
    # - `args`: Array of arguments matching the function's parameter types
    #
    # Returns an array of values matching the function's result types.
    # Raises `KeyError` if the export is not found.
    # Raises an error if the export is not a function.
    #
    # ## Example
    #
    # ```
    # result = instance.call("add", [Awsm::Value.i32(2), Awsm::Value.i32(3)])
    # puts result[0].as_i32 # => 5
    # ```
    def call(name : String, args : Array(Value)) : Array(Value)
      export = @exports[name]?
      raise KeyError.new("Export not found: #{name}") unless export
      raise "Export is not a function: #{name}" unless export.kind.function?

      call_store_function(@function_addrs[export.index], args)
    end

    # The exported memory called *name*, if there is one.
    def exported_memory?(name : String) : Memory?
      return unless export = @exports[name]?
      @store.memory(@memory_addrs[export.index]) if export.kind.memory?
    end

    # Runs a function owned by this instance (or a host function) given its store address.
    # :nodoc:
    def call_store_function(func_idx : UInt32, args : Array(Value)) : Array(Value)
      # 100% JIT-only execution from call 1 (Baseline -> Optimized), including gas metering,
      # memory64, host imports, WasmGC, SIMD, and Exception Handling!
      func = @store.function(func_idx)
      case func
      when Store::HostFunction
        raise Error::WrongNumberOfArguments.new(func.type.params.types.size, args.size) if args.size != func.type.params.types.size
        return func.invoke(args)
      when Store::WasmFunction
        raise Error::WrongNumberOfArguments.new(func.type.params.types.size, args.size) if args.size != func.type.params.types.size
        if (owner = func.owner) && !owner.same?(self)
          return owner.call_store_function(func_idx, args)
        end
        gas_metering = !@limits.max_instructions.nil?
        mem64 = !@memory_addrs.empty? && @store.memory(@memory_addrs[0]).memory64?
        ensure_jit_func_table(func) unless gas_metering
        jit_fn = func.jit_function(JIT::JitConfig.default, gas_metering, mem64)
        raise Error::RuntimeError.new("JIT compilation failed for function #{func_idx}") unless jit_fn
        func.jit_call_count &+= 1_u32
        ft_ptr = gas_metering ? Pointer(Pointer(Void)).null : (@jit_func_table.try(&.to_unsafe) || Pointer(Pointer(Void)).null)
        ft_size = gas_metering ? 0_u32 : (@jit_func_table.try(&.size.to_u32) || 0_u32)
        bc = func.compiled_bytecode
        return JIT::Engine.run(
          jit_fn, args, @store, @memory_addrs, @limits, JIT::JitConfig.default,
          ft_ptr, ft_size, @global_addrs, Pointer(UInt64).null,
          bc.try(&.helper_ops), @table_addrs, @function_addrs, @module,
          @tag_addrs, bc.try(&.try_tables), instance: self
        ).not_nil!
      else
        raise Error::RuntimeError.new("Unknown function type: #{func.class}")
      end
    end

    # Zero-allocation typed fast path for calling `(i32, i32) -> i32` exported functions.
    #
    # Bypasses `Array(Value)` boxing on JIT-supported targets when gas metering is disabled
    # and the module uses neither globals nor memory64, falling back transparently to `#call`
    # otherwise.
    #
    # Parameters:
    # - `name`: Name of the exported `(i32, i32) -> i32` function
    # - `arg0`: First `Int32` argument
    # - `arg1`: Second `Int32` argument
    #
    # Returns the `Int32` result of the exported function.
    # Raises `KeyError` if `name` is not exported, or a runtime error/trap if execution fails.
    #
    # ```
    # sum = instance.call_i32("add", 2, 3)
    # sum # => 5
    # ```
    def call_i32(name : String, arg0 : Int32, arg1 : Int32) : Int32
      export = @exports[name]?
      raise KeyError.new("Export not found: #{name}") unless export
      raise "Export is not a function: #{name}" unless export.kind.function?

      func_idx = @function_addrs[export.index]
      if JIT::Engine.supported? && @limits.max_instructions.nil?
        func = @store.function(func_idx)
        if func.is_a?(Store::WasmFunction) && @global_addrs.empty? &&
           func.type.params.types.size == 2 && func.type.results.types.size == 1
          ensure_jit_func_table(func)
          if jit_fn = func.jit_function
            func.jit_call_count &+= 1_u32
            mem0 = @memory_addrs.empty? ? nil : @store.memory(@memory_addrs[0])
            unless mem0 && mem0.memory64?
              mem_base = mem0 ? mem0.unsafe_data_ptr : Pointer(UInt8).null
              mem_size = mem0 ? mem0.byte_size : 0_u64
              max_depth = @limits.max_call_depth.try(&.to_i32) || 1024
              ft_ptr = @jit_func_table.try(&.to_unsafe) || Pointer(Pointer(Void)).null
              ft_size = @jit_func_table.try(&.size.to_u32) || 0_u32
              return JIT::Engine.run_i32(jit_fn, arg0, arg1, mem_base, mem_size, max_depth, JIT::JitConfig.default, ft_ptr, ft_size)
            end
          end
        end
      end

      call(name, [Value.i32(arg0), Value.i32(arg1)])[0].as_i32
    end

    # Calls a function by its module function index.
    #
    # This is used internally for calling the start function.
    #
    # Parameters:
    # - `module_func_idx`: The function index in the module's function index space
    # - `args`: Array of arguments
    #
    # Returns the function's results.
    private def call_by_index(module_func_idx : UInt32, args : Array(Value)) : Array(Value)
      raise "Function index out of bounds" if module_func_idx >= @function_addrs.size
      store_func_idx = @function_addrs[module_func_idx]
      call_store_function(store_func_idx, args)
    end

    # Lazily initializes the module-wide JIT function table for cross-function direct calls
    # (only triggered if a function actually calls another function in the same module).
    private def ensure_jit_func_table(entry_func : Store::WasmFunction) : Nil
      return if @jit_table_ready || @function_addrs.size <= 1
      bc = entry_func.compiled_bytecode
      return unless bc
      self_idx = entry_func.module_func_idx
      has_cross_call = bc.ops.any? { |op| op.op.call? && op.a != self_idx }
      return unless has_cross_call

      @jit_table_ready = true
      count = @function_addrs.size
      table = Slice(Pointer(Void)).new(count, Pointer(Void).null)
      sigs = Array({Int32, Int32}).new(count, {-1, -1})

      # Pass 1: collect signatures for all bytecode-compilable WasmFunctions
      count.times do |idx|
        f = @store.function(@function_addrs[idx])
        if f.is_a?(Store::WasmFunction) && f.owner.same?(self)
          if fbc = f.compiled_bytecode
            sigs[idx] = {fbc.param_count, fbc.local_count}
          end
        end
      end

      # Pass 2: attach table/sigs and compile all compilable module functions at Tier::Optimized
      failed = false
      count.times do |idx|
        f = @store.function(@function_addrs[idx])
        if f.is_a?(Store::WasmFunction) && sigs[idx][0] >= 0
          f.module_func_sigs = sigs
          f.jit_func_table = table.to_unsafe
          f.jit_func_table_size = count.to_u32
          f.reset_jit_cache
        end
      end

      count.times do |idx|
        f = @store.function(@function_addrs[idx])
        if f.is_a?(Store::WasmFunction) && sigs[idx][0] >= 0
          if jf = f.jit_function(JIT::JitConfig.always_optimized)
            table[idx] = jf.buffer.ptr
          else
            sigs[idx] = {-1, -1}
            failed = true
          end
        end
      end

      # If any callee failed to compile, re-invalidate callers that referenced it so they fall back cleanly
      if failed
        count.times do |idx|
          f = @store.function(@function_addrs[idx])
          if f.is_a?(Store::WasmFunction) && sigs[idx][0] >= 0
            if fbc = f.compiled_bytecode
              if fbc.ops.any? { |op| op.op.call? && op.a < count && sigs[op.a][0] < 0 }
                f.reset_jit_cache
                table[idx] = Pointer(Void).null
              end
            end
          end
        end
      end

      @jit_func_table = table
      @jit_func_sigs = sigs
    end

    # Gets the store address of an exported function.
    #
    # Parameters:
    # - `name`: The name of the exported function
    #
    # Returns the function's index in the store.
    # Raises an error if the export is not found or is not a function.
    def function_addr(name : String) : UInt32
      export = @exports[name]?
      raise "Export not found: #{name}" unless export
      raise "Export is not a function: #{name}" unless export.kind.function?

      @function_addrs[export.index]
    end
  end
end
