require "json"

# Core WebAssembly runtime store and entity container types.
#
# ```
# store = Awsm::Runtime::Store.new
# mem_idx = store.add_memory(Awsm::Runtime::Memory.new(Awsm::Types::Limits.new(1_u32)))
# ```
module Awsm::Runtime
  # The runtime store manages all WebAssembly runtime instances and their lifecycle.
  #
  # The `Store` is the central repository for all runtime objects in a WebAssembly module,
  # including functions, tables, memories, globals, and data/element segments. It provides
  # thread-safe access to these instances when compiled with the `-Dmt` flag.
  #
  # ## Thread Safety
  #
  # When compiled with the `-Dmt` flag, all operations on the store are protected by a
  # mutex to ensure thread-safe concurrent access. Without this flag, the locking
  # overhead is eliminated.
  #
  # ## Example
  #
  # ```
  # store = Awsm::Runtime::Store.new
  #
  # # Add a function type
  # func_type = Awsm::Types::FuncType.new(
  #   params: Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
  #   results: Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
  # )
  # type_idx = store.add_type(func_type)
  #
  # # Add a host function
  # host_fn = Awsm::Runtime::Store::HostFunction.new(func_type, ->(args : Array(Awsm::Value)) {
  #   [Awsm::Value.i32(args[0].as_i32 * 2)]
  # })
  # func_idx = store.add_function(host_fn)
  # ```
  class Store
    # Base class for function instances, representing either WebAssembly or host functions.
    #
    # Function instances encapsulate executable code and provide a uniform interface
    # for both WebAssembly functions and host-provided functions.
    #
    # ```
    # func : Awsm::Runtime::Store::FunctionInstance = store.function(0_u32)
    # func.type.params.types.size
    # ```
    abstract class FunctionInstance
      # Returns the function's type signature.
      #
      # Returns the `FuncType` that describes the parameter and result types.
      abstract def type : Types::FuncType

      # Invokes the function with the given arguments.
      #
      # Parameters:
      # - `args`: Array of `Value` objects matching the function's parameter types
      #
      # Returns an array of `Value` objects matching the function's result types.
      abstract def invoke(args : Array(Value)) : Array(Value)
    end

    # Represents a WebAssembly function defined within a module.
    #
    # WASM functions contain their code in the form of an AST and maintain
    # a reference to their type signature, local variables, and lazily compiled
    # bytecode / tiered JIT machine code caches.
    #
    # ```
    # wasm_fn = Awsm::Runtime::Store::WasmFunction.new(func_type, ast_func, "add")
    # idx = store.add_function(wasm_fn)
    # ```
    class WasmFunction < FunctionInstance
      # The function's type signature
      getter type : Types::FuncType

      # The function's AST representation containing the instruction body
      getter code : AST::Function

      # Flattened array of all locals (parameters + local variables)
      getter locals : Array(Types::ValueType)

      # Optional name for this function (from export or name section)
      getter name : String?

      # Instance address spaces for cross-module calls, tail calls, and call_ref
      property memory_addrs : Array(UInt32)? = nil
      property table_addrs : Array(UInt32)? = nil
      property function_addrs : Array(UInt32)? = nil
      property tag_addrs : Array(UInt32)? = nil
      property ast_module : AST::Module? = nil
      property module_func_idx : UInt32? = nil
      property module_func_sigs : Array({Int32, Int32})? = nil
      # Instance whose index spaces this function's code refers to.
      # :nodoc:
      property owner : ModuleInstance? = nil

      property jit_func_table : Pointer(Pointer(Void)) = Pointer(Pointer(Void)).null
      property jit_func_table_size : UInt32 = 0_u32
      property jit_call_count : UInt32 = 0_u32

      @compiled_bytecode : CompiledFunction? = nil
      @bytecode_attempted : Bool = false
      @jit_baseline : JIT::CompiledJitFunction? = nil
      @jit_baseline_attempted : Bool = false
      @jit_optimized : JIT::CompiledJitFunction? = nil
      @jit_optimized_attempted : Bool = false
      @jit_gas_baseline : JIT::CompiledJitFunction? = nil
      @jit_gas_baseline_attempted : Bool = false
      @jit_gas_optimized : JIT::CompiledJitFunction? = nil
      @jit_gas_optimized_attempted : Bool = false

      # Lazily compiles and caches the flat bytecode (`CompiledFunction`) for this function.
      #
      # Returns the compiled bytecode, or `nil` if the function cannot be compiled.
      # :nodoc:
      def compiled_bytecode : CompiledFunction?
        unless @bytecode_attempted
          @bytecode_attempted = true
          @compiled_bytecode = BytecodeCompiler.compile(self)
        end
        @compiled_bytecode
      end

      # Clears all cached baseline, optimized, and gas-metered JIT artifacts so the
      # function will be recompiled on its next invocation.
      # :nodoc:
      def reset_jit_cache : Nil
        @jit_baseline = nil
        @jit_baseline_attempted = false
        @jit_optimized = nil
        @jit_optimized_attempted = false
        @jit_gas_baseline = nil
        @jit_gas_baseline_attempted = false
        @jit_gas_optimized = nil
        @jit_gas_optimized_attempted = false
      end

      # Compiles or retrieves a cached native JIT function using V8-style 2-tier compilation.
      #
      # Starts at `Tier::Baseline` for fast startup and automatically promotes to
      # `Tier::Optimized` once `jit_call_count >= config.reopt_threshold`.
      #
      # Parameters:
      # - `config`: JIT tiering configuration (defaults to `JIT::JitConfig.default`)
      # - `gas_metering`: When `true`, compiles/returns the gas-metered variant
      # - `memory64`: When `true`, lowers memory operations for 64-bit linear memory
      #
      # Returns the `JIT::CompiledJitFunction`, or `nil` if JIT compilation fails.
      # :nodoc:
      def jit_function(config : JIT::JitConfig = JIT::JitConfig.default, gas_metering : Bool = false, memory64 : Bool = false) : JIT::CompiledJitFunction?
        want_optimized = config.initial_tier.optimized? || @jit_call_count >= config.reopt_threshold
        if gas_metering
          if want_optimized
            unless @jit_gas_optimized_attempted
              @jit_gas_optimized_attempted = true
              if bc = compiled_bytecode
                @jit_gas_optimized = JIT::Engine.compile(bc, @module_func_idx, JIT::Tier::Optimized, @module_func_sigs, true, memory64)
              end
            end
            return @jit_gas_optimized if @jit_gas_optimized
          end
          unless @jit_gas_baseline_attempted
            @jit_gas_baseline_attempted = true
            if bc = compiled_bytecode
              @jit_gas_baseline = JIT::Engine.compile(bc, @module_func_idx, JIT::Tier::Baseline, @module_func_sigs, true, memory64)
            end
          end
          return @jit_gas_baseline
        end

        if want_optimized
          unless @jit_optimized_attempted
            @jit_optimized_attempted = true
            if bc = compiled_bytecode
              @jit_optimized = JIT::Engine.compile(bc, @module_func_idx, JIT::Tier::Optimized, @module_func_sigs, false, memory64)
              if (jf = @jit_optimized) && (idx = @module_func_idx) && !@jit_func_table.null? && idx < @jit_func_table_size
                @jit_func_table[idx] = jf.buffer.ptr
              end
            end
          end
          return @jit_optimized if @jit_optimized
        end

        unless @jit_baseline_attempted
          @jit_baseline_attempted = true
          if bc = compiled_bytecode
            @jit_baseline = JIT::Engine.compile(bc, @module_func_idx, JIT::Tier::Baseline, @module_func_sigs, false, memory64)
            if (jf = @jit_baseline) && (idx = @module_func_idx) && !@jit_func_table.null? && idx < @jit_func_table_size
              @jit_func_table[idx] = jf.buffer.ptr
            end
          end
        end
        @jit_baseline
      end

      @store : Store?

      # Creates a new WASM function instance.
      #
      # Parameters:
      # - `type`: The function's type signature
      # - `code`: The AST representation of the function's code
      # - `name`: Optional name for debugging/tracing
      def initialize(@type : Types::FuncType, @code : AST::Function, @name : String? = nil)
        # Expand local declarations into flat array
        @locals = @type.params.types.dup
        @code.locals.each do |local_type|
          @locals << local_type
        end
        @store = nil
      end

      # Serializes the function's optional name, parameter types, and result types to JSON.
      #
      # Parameters:
      # - `json`: The `JSON::Builder` to write into
      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "name", @name if @name
          json.field "params" do
            json.array do
              @type.params.types.each { |t| json.string(t.to_s) }
            end
          end
          json.field "results" do
            json.array do
              @type.results.types.each { |t| json.string(t.to_s) }
            end
          end
        end
      end

      # Sets the store reference after the function is added to a store.
      #
      # Parameters:
      # - `store`: The store that now owns this function instance
      def store=(store : Store)
        @store = store
      end

      # Attempts to invoke the function directly.
      #
      # NOTE: This method should not be called directly. Use `Executor#execute_function` instead,
      # as it properly manages the execution context and store access.
      #
      # Raises an error indicating the correct way to execute WASM functions.
      def invoke(args : Array(Value)) : Array(Value)
        # This needs to create an executor and execute the function
        # But we need access to the store, which creates a circular dependency
        # For now, raise an error - execution should go through Executor.execute_function
        raise "WasmFunction.invoke should not be called directly - use Executor.execute_function"
      end
    end

    # Represents a host-provided function callable from WebAssembly.
    #
    # Host functions bridge the gap between WebAssembly and the host environment,
    # allowing WASM modules to call Crystal code.
    #
    # ## Example
    #
    # ```
    # # Create a host function that doubles an i32
    # func_type = Awsm::Types::FuncType.new(
    #   params: Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
    #   results: Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
    # )
    # host_fn = Awsm::Runtime::Store::HostFunction.new(func_type, ->(args : Array(Awsm::Value)) {
    #   [Awsm::Value.i32(args[0].as_i32 * 2)]
    # })
    # ```
    class HostFunction < FunctionInstance
      # The function's type signature
      getter type : Types::FuncType

      @callback : Proc(Caller, Array(Value), Array(Value))

      # Creates a new host function.
      #
      # Parameters:
      # - `type`: The function's type signature
      # - `callback`: A proc that takes an array of arguments and returns an array of results
      def initialize(@type : Types::FuncType, callback : Proc(Array(Value), Array(Value)))
        @callback = ->(_caller : Caller, args : Array(Value)) { callback.call(args) }
      end

      # Creates a host function that is told which instance called it.
      def initialize(@type : Types::FuncType, @callback : Proc(Caller, Array(Value), Array(Value)))
      end

      # Invokes the host function with the given arguments.
      #
      # Parameters:
      # - `args`: Array of `Value` objects matching the function's parameter types
      #
      # Returns an array of `Value` objects matching the function's result types.
      def invoke(args : Array(Value), caller : Caller = Caller.new(nil)) : Array(Value)
        @callback.call(caller, args)
      end
    end

    # Represents a WebAssembly table instance.
    #
    # Tables are resizable arrays of references (typically function references).
    # They allow WebAssembly to implement indirect function calls and store references
    # that can't be stored in linear memory.
    #
    # ```
    # table_type = Awsm::Types::TableType.new(
    #   Awsm::Types::ValueType::FuncRef,
    #   Awsm::Types::Limits.new(min: 2_u32, max: 10_u32)
    # )
    # table = Awsm::Runtime::Store::TableInstance.new(table_type)
    # table.set(0_u32, 0_u32)
    # table.get(0_u32) # => 0_u32
    # ```
    class TableInstance
      # The table's type, including element type and size limits
      getter table_type : Types::TableType

      @elements : Array(UInt32?)

      # Creates a new table instance.
      #
      # Parameters:
      # - `table_type`: The table's type specification
      #
      # Initializes the table with the minimum size specified in the type,
      # with all elements set to nil (null reference).
      def initialize(@table_type : Types::TableType)
        @elements = Array(UInt32?).new(table_type.limits.min, nil)
      end

      # Returns the current size of the table in elements.
      def size : UInt32
        @elements.size.to_u32
      end

      # Grows the table by the specified delta.
      #
      # Parameters:
      # - `delta`: Number of elements to add to the table
      # - `init_value`: Initial value for new elements (typically nil)
      #
      # Returns the old size on success, or -1 if the table cannot grow
      # (e.g., would exceed the maximum size limit).
      def grow(delta : UInt32, init_value : UInt32?) : Int32
        new_size = size + delta

        # Check against max
        if @table_type.limits.max
          return -1 if new_size > @table_type.limits.max.not_nil!
        end

        old_size = size
        @elements.concat(Array.new(delta.to_i32, init_value))
        old_size.to_i32
      end

      # Gets the element at the specified index.
      #
      # Parameters:
      # - `index`: The index to retrieve
      #
      # Returns the element value (function index or nil).
      # Raises `TableAccessOutOfBounds` if the index is out of bounds.
      def get(index : UInt32) : UInt32?
        raise Error::TableAccessOutOfBounds.new(index, size) if index >= size
        @elements[index]
      end

      # Sets the element at the specified index.
      #
      # Parameters:
      # - `index`: The index to set
      # - `value`: The value to store (function index or nil)
      #
      # Raises `TableAccessOutOfBounds` if the index is out of bounds.
      def set(index : UInt32, value : UInt32?) : Nil
        raise Error::TableAccessOutOfBounds.new(index, size) if index >= size
        @elements[index] = value
      end
    end

    # Represents a WebAssembly global variable instance.
    #
    # Globals are typed values that can be either mutable or immutable.
    # They provide module-wide state storage.
    #
    # ```
    # gtype = Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, mutable: true)
    # global = Awsm::Runtime::Store::GlobalInstance.new(gtype, Awsm::Value.i32(0))
    # global.set(Awsm::Value.i32(42))
    # global.get.as_i32 # => 42
    # ```
    class GlobalInstance
      # The global's type, including value type and mutability
      getter global_type : Types::GlobalType

      @value : Value

      # Creates a new global instance.
      #
      # Parameters:
      # - `global_type`: The global's type specification
      # - `value`: The initial value for the global
      def initialize(@global_type : Types::GlobalType, @value : Value)
      end

      # Returns the current value of the global.
      def get : Value
        @value
      end

      # Sets the global to a new value.
      #
      # Parameters:
      # - `value`: The new value to store
      #
      # Raises `ValidationError` if attempting to modify an immutable global.
      def set(value : Value) : Nil
        raise Error::ValidationError.new("Cannot mutate immutable global") unless @global_type.mutable
        @value = value
      end
    end

    # Store contents
    @types : Array(Types::FuncType)
    @functions : Array(FunctionInstance)
    @tables : Array(TableInstance)
    @memories : Array(Memory)
    @globals : Array(GlobalInstance)
    @data_segments : Array(Bytes?)          # Data segments (nil if dropped)
    @elem_segments : Array(Array(UInt32?)?) # Element segments (nil if dropped)

    {% if flag?(:mt) %}
      @mutex : Mutex = Mutex.new

      private def with_lock(&block)
        @mutex.synchronize { yield }
      end
    {% else %}
      private def with_lock(&block)
        yield
      end
    {% end %}

    # Creates a new empty store.
    def initialize
      @types = [] of Types::FuncType
      @functions = [] of FunctionInstance
      @tables = [] of TableInstance
      @memories = [] of Memory
      @globals = [] of GlobalInstance
      @data_segments = [] of Bytes?
      @elem_segments = [] of Array(UInt32?)?
      @structs = [] of GcStructInstance
      @arrays = [] of GcArrayInstance
      @tags = [] of TagInstance
      @exns = [] of ExnInstance
    end

    # Adds a function type to the store.
    #
    # Parameters:
    # - `type`: The function type to add
    #
    # Returns the index of the newly added type.
    def add_type(type : Types::FuncType) : UInt32
      with_lock do
        @types << type
        (@types.size - 1).to_u32
      end
    end

    # Retrieves a function type by index.
    #
    # Parameters:
    # - `index`: The type index
    #
    # Returns the function type at the specified index.
    # Raises `InvalidTypeIndex` if the index is out of bounds.
    def type(index : UInt32) : Types::FuncType
      with_lock do
        raise Error::InvalidTypeIndex.new(index) if index >= @types.size
        @types[index]
      end
    end

    # Returns the number of types in the store.
    def type_count : UInt32
      with_lock { @types.size.to_u32 }
    end

    # Adds a function instance to the store.
    #
    # Parameters:
    # - `func`: The function instance to add
    #
    # Returns the index of the newly added function.
    def add_function(func : FunctionInstance) : UInt32
      with_lock do
        @functions << func
        (@functions.size - 1).to_u32
      end
    end

    # Retrieves a function instance by index.
    #
    # Parameters:
    # - `index`: The function index
    #
    # Returns the function instance at the specified index.
    # Raises `InvalidFunctionIndex` if the index is out of bounds.
    def function(index : UInt32) : FunctionInstance
      with_lock do
        raise Error::InvalidFunctionIndex.new(index) if index >= @functions.size
        @functions[index]
      end
    end

    # Returns the number of functions in the store.
    def function_count : UInt32
      with_lock { @functions.size.to_u32 }
    end

    # Adds a table instance to the store.
    #
    # Parameters:
    # - `table`: The table instance to add
    #
    # Returns the index of the newly added table.
    def add_table(table : TableInstance) : UInt32
      with_lock do
        @tables << table
        (@tables.size - 1).to_u32
      end
    end

    # Retrieves a table instance by index.
    #
    # Parameters:
    # - `index`: The table index
    #
    # Returns the table instance at the specified index.
    # Raises `InvalidTableIndex` if the index is out of bounds.
    def table(index : UInt32) : TableInstance
      with_lock do
        raise Error::InvalidTableIndex.new(index) if index >= @tables.size
        @tables[index]
      end
    end

    # Returns the number of tables in the store.
    def table_count : UInt32
      with_lock { @tables.size.to_u32 }
    end

    # Adds a memory instance to the store.
    #
    # Parameters:
    # - `memory`: The memory instance to add
    #
    # Returns the index of the newly added memory.
    def add_memory(memory : Memory) : UInt32
      with_lock do
        @memories << memory
        (@memories.size - 1).to_u32
      end
    end

    # Retrieves a memory instance by index.
    #
    # Parameters:
    # - `index`: The memory index
    #
    # Returns the memory instance at the specified index.
    # Raises `InvalidMemoryIndex` if the index is out of bounds.
    def memory(index : UInt32) : Memory
      with_lock do
        raise Error::InvalidMemoryIndex.new(index) if index >= @memories.size
        @memories[index]
      end
    end

    # Returns the number of memories in the store.
    def memory_count : UInt32
      with_lock { @memories.size.to_u32 }
    end

    # Adds a global instance to the store.
    #
    # Parameters:
    # - `global`: The global instance to add
    #
    # Returns the index of the newly added global.
    def add_global(global : GlobalInstance) : UInt32
      with_lock do
        @globals << global
        (@globals.size - 1).to_u32
      end
    end

    # Retrieves a global instance by index.
    #
    # Parameters:
    # - `index`: The global index
    #
    # Returns the global instance at the specified index.
    # Raises `InvalidGlobalIndex` if the index is out of bounds.
    def global(index : UInt32) : GlobalInstance
      with_lock do
        raise Error::InvalidGlobalIndex.new(index) if index >= @globals.size
        @globals[index]
      end
    end

    # Returns the number of globals in the store.
    def global_count : UInt32
      with_lock { @globals.size.to_u32 }
    end

    # Adds a data segment to the store.
    #
    # Data segments are used to initialize memory during module instantiation
    # or via the `memory.init` instruction.
    #
    # Parameters:
    # - `data`: The data bytes
    #
    # Returns the index of the newly added data segment.
    def add_data_segment(data : Bytes) : UInt32
      with_lock do
        @data_segments << data
        (@data_segments.size - 1).to_u32
      end
    end

    # Retrieves a data segment by index.
    #
    # Parameters:
    # - `index`: The data segment index
    #
    # Returns the data segment bytes, or nil if it has been dropped.
    # Raises an error if the index is out of bounds.
    def data_segment(index : UInt32) : Bytes?
      with_lock do
        raise "Invalid data segment index: #{index}" if index >= @data_segments.size
        @data_segments[index]
      end
    end

    # Drops a data segment, freeing its memory.
    #
    # After dropping, the segment cannot be used for memory initialization.
    #
    # Parameters:
    # - `index`: The data segment index to drop
    #
    # Raises an error if the index is out of bounds.
    def drop_data_segment(index : UInt32) : Nil
      with_lock do
        raise "Invalid data segment index: #{index}" if index >= @data_segments.size
        @data_segments[index] = nil
      end
    end

    # Returns the number of data segments in the store.
    def data_segment_count : UInt32
      with_lock { @data_segments.size.to_u32 }
    end

    # Adds an element segment to the store.
    #
    # Element segments are used to initialize tables during module instantiation
    # or via the `table.init` instruction.
    #
    # Parameters:
    # - `elems`: Array of element values (function indices or nil)
    #
    # Returns the index of the newly added element segment.
    def add_elem_segment(elems : Array(UInt32?)) : UInt32
      with_lock do
        @elem_segments << elems
        (@elem_segments.size - 1).to_u32
      end
    end

    # Retrieves an element segment by index.
    #
    # Parameters:
    # - `index`: The element segment index
    #
    # Returns the element segment array, or nil if it has been dropped.
    # Raises an error if the index is out of bounds.
    def elem_segment(index : UInt32) : Array(UInt32?)?
      with_lock do
        raise "Invalid element segment index: #{index}" if index >= @elem_segments.size
        @elem_segments[index]
      end
    end

    # Drops an element segment, freeing its memory.
    #
    # After dropping, the segment cannot be used for table initialization.
    #
    # Parameters:
    # - `index`: The element segment index to drop
    #
    # Raises an error if the index is out of bounds.
    def drop_elem_segment(index : UInt32) : Nil
      with_lock do
        raise "Invalid element segment index: #{index}" if index >= @elem_segments.size
        @elem_segments[index] = nil
      end
    end

    # Returns the number of element segments in the store.
    def elem_segment_count : UInt32
      with_lock { @elem_segments.size.to_u32 }
    end

    # --- Wasm 3.0 GC Heap & Exception Storage ---

    # Allocates a WasmGC struct instance in the store's GC heap.
    #
    # Parameters:
    # - `inst`: The `GcStructInstance` to store
    #
    # Returns the store address (`UInt32`) of the allocated struct.
    def add_struct(inst : GcStructInstance) : UInt32
      with_lock do
        @structs << inst
        (@structs.size - 1).to_u32
      end
    end

    # Retrieves a WasmGC struct instance by its store address.
    #
    # Parameters:
    # - `addr`: Store address of the struct
    #
    # Returns the `GcStructInstance` at `addr`.
    # Raises `Error::Trap` if `addr` is out of bounds.
    def gc_struct(addr : UInt32) : GcStructInstance
      with_lock do
        raise Error::Trap.new("Invalid struct reference: #{addr}") if addr >= @structs.size
        @structs[addr]
      end
    end

    # Allocates a WasmGC array instance in the store's GC heap.
    #
    # Parameters:
    # - `inst`: The `GcArrayInstance` to store
    #
    # Returns the store address (`UInt32`) of the allocated array.
    def add_array(inst : GcArrayInstance) : UInt32
      with_lock do
        @arrays << inst
        (@arrays.size - 1).to_u32
      end
    end

    # Retrieves a WasmGC array instance by its store address.
    #
    # Parameters:
    # - `addr`: Store address of the array
    #
    # Returns the `GcArrayInstance` at `addr`.
    # Raises `Error::Trap` if `addr` is out of bounds.
    def gc_array(addr : UInt32) : GcArrayInstance
      with_lock do
        raise Error::Trap.new("Invalid array reference: #{addr}") if addr >= @arrays.size
        @arrays[addr]
      end
    end

    # Registers a Wasm 3.0 exception tag instance in the store.
    #
    # Parameters:
    # - `tag`: The `TagInstance` to add
    #
    # Returns the store address (`UInt32`) of the added tag.
    def add_tag(tag : TagInstance) : UInt32
      with_lock do
        @tags << tag
        (@tags.size - 1).to_u32
      end
    end

    # Retrieves a Wasm 3.0 exception tag instance by its store address.
    #
    # Parameters:
    # - `addr`: Store address of the tag
    #
    # Returns the `TagInstance` at `addr`.
    # Raises `Error::Trap` if `addr` is out of bounds.
    def tag(addr : UInt32) : TagInstance
      with_lock do
        raise Error::Trap.new("Invalid tag index: #{addr}") if addr >= @tags.size
        @tags[addr]
      end
    end

    # Allocates a thrown Wasm 3.0 exception instance in the store.
    #
    # Parameters:
    # - `exn`: The `ExnInstance` carrying the tag address and payload values
    #
    # Returns the store address (`UInt32`) of the allocated exception.
    def add_exn(exn : ExnInstance) : UInt32
      with_lock do
        @exns << exn
        (@exns.size - 1).to_u32
      end
    end

    # Retrieves a Wasm 3.0 exception instance by its store address.
    #
    # Parameters:
    # - `addr`: Store address of the exception
    #
    # Returns the `ExnInstance` at `addr`.
    # Raises `Error::Trap` if `addr` is out of bounds.
    def exn(addr : UInt32) : ExnInstance
      with_lock do
        raise Error::Trap.new("Invalid exception reference: #{addr}") if addr >= @exns.size
        @exns[addr]
      end
    end
  end
end
