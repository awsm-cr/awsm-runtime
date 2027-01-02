module Awsm::Runtime
  # An instantiated module.
  #
  # ```
  # instance = Awsm::Runtime::ModuleInstance.new(Awsm::Runtime::Store.new, mod)
  # instance.call("add", [Awsm::Value.i32(2), Awsm::Value.i32(3)]) # => [i32(5)]
  # instance.exports.keys                                          # => ["add"]
  # ```
  class ModuleInstance
    # Store that owns this instance.
    getter store : Store
    # Execution limits applied to this instance's allocations and calls.
    getter limits : ExecutionLimits
    # Everything the module exports, by name.
    getter exports = {} of String => Extern
    # :nodoc:
    # Compiled module backing this instance.
    getter compiled : CompiledModule
    # :nodoc:
    # Machine code table used by this instance (metered or unmetered).
    getter code : JIT::ModuleCode
    # :nodoc:
    # Pointer to the JIT ABI instance layout in memory.
    getter raw : Abi::Instance*
    # :nodoc:
    # Canonicalized types of the module in the store's registry.
    getter types : Types::ResolvedTypes
    # :nodoc:
    # Memory index space, including imports.
    getter memories = [] of Memory
    # :nodoc:
    # Table index space, including imports.
    getter tables = [] of Table
    # :nodoc:
    # Global index space, including imports.
    getter globals = [] of Global
    # :nodoc:
    # Tag index space, including imports.
    getter tags = [] of Tag
    # :nodoc:
    # Passive and active data segments of the module.
    getter data : Array(Segment(UInt8))
    # :nodoc:
    # Passive and active element segments of the module.
    getter elements : Array(Segment(Void*))

    @layout : JIT::InstanceLayout
    @imported_functions = [] of Function
    @functions = {} of UInt32 => Function
    @functions_lock = Sync::RWLock.new

    # Validates and compiles *mod*, then instantiates it.
    def self.new(store : Store, mod : AST::Module, linker : Linker = Linker.new, limits : ExecutionLimits = ExecutionLimits.default) : ModuleInstance
      new(store, store.compile(limits) { CompiledModule.new(mod) }, linker, limits)
    end

    # Instantiates a module with imports from *linker* and runs its start
    # function.
    #
    # Raises `Error::ImportError` if an import is missing or does not match,
    # `Error::Trap` if a segment does not fit or the start function traps, and
    # `Error::RuntimeError` or `Error::WorkLimitExceeded` if the module needs more
    # than *limits* allow.
    def initialize(@store : Store, @compiled : CompiledModule, linker : Linker = Linker.new, @limits : ExecutionLimits = ExecutionLimits.default)
      @code = @compiled.code(metered: !@limits.max_instructions.nil?)
      mod = @compiled.module
      @types = @store.registry.resolve(mod.types)
      @layout = @compiled.info.layout
      @raw = GC.malloc(@layout.size).as(Abi::Instance*)
      @data = mod.data.map { |segment| Segment.new(segment.init) }
      @elements = Array(Segment(Void*)).new(mod.elements.size)
      @raw.value.owner = Pointer(Void).new(object_id)
      @types.each_with_index { |type, i| slot(@layout.types, i).value = @store.infos[type].as(Void*) }
      @store.synchronize do
        @store.compile(@limits) do
          Work.spend(mod.imports.size + mod.functions.size + mod.exports.size + mod.data.size)
          import(mod, linker)
          define(mod)
          # From here on, other threads may see references to the functions.
          Cells.publish
          mod.exports.each { |export| @exports[export.name] = entity(export) }
          initialize_tables(mod)
          initialize_memories(mod)
        end
        mod.start.try { |index| function(index).call }
      end
    end

    # Calls an exported function.
    #
    # Raises `Error::ExportNotFound` or `Error::NotAFunction` if there is none,
    # and otherwise like `Function#call`.
    def call(name : String, args : Array(Value) = [] of Value) : Array(Value)
      export = @exports[name]? || raise Error::ExportNotFound.new(name)
      raise Error::NotAFunction.new(name) unless export.is_a?(Function)
      export.call(args)
    end

    # The export of a name, or nil.
    def export?(name : String) : Extern?
      @exports[name]?
    end

    # The module this is an instance of.
    def module : AST::Module
      @compiled.module
    end

    # :nodoc:
    # Function by index in the module, whether or not it is exported.
    def function(index : UInt32) : Function
      known = @imported_functions[index]? || @functions_lock.read { @functions[index]? }
      return known if known
      type_index = @compiled.info.functions[index]
      function = Function.new(@store, function_pointer(index), @compiled.info.func_type(type_index),
        @types[type_index], @types, @limits)
      @functions_lock.write { @functions[index] ||= function }
    end

    # :nodoc:
    # Returns the `Abi::Function` pointer for function *index* (imported or defined).
    def function_pointer(index : UInt32) : Abi::Function*
      if imported = @imported_functions[index]?
        imported.pointer
      else
        (@raw.as(UInt8*) + @layout.function(index)).as(Abi::Function*)
      end
    end

    # :nodoc:
    # Runtime type of a type of the module.
    def type_info(index : UInt32) : Abi::TypeInfo*
      slot(@layout.types, index).value.as(Abi::TypeInfo*)
    end

    # Returns a pointer to the *index*-th pointer slot at byte *offset* in `@raw`.
    private def slot(offset : Int32, index : Int) : Void**
      (@raw.as(UInt8*) + offset).as(Void**) + index
    end

    # Resolves *export* to its corresponding runtime `Extern` entity.
    private def entity(export : AST::Export) : Extern
      case export.kind
      in .function? then function(export.index)
      in .table?    then @tables[export.index]
      in .memory?   then @memories[export.index]
      in .global?   then @globals[export.index]
      in .tag?      then @tags[export.index]
      end
    end

    # Resolves all imports of *mod* from *linker* and wires them into `@raw`.
    private def import(mod, linker) : Nil
      mod.imports.each do |import|
        case value = linker.resolve(import, @store, @types)
        in Function
          slot(@layout.imported_functions, @imported_functions.size).value = value.pointer.as(Void*)
          @imported_functions << value
        in Table  then add(value)
        in Memory then add(value)
        in Global then add(value)
        in Tag    then add(value)
        end
      end
      # Generated code loads the bounds of the first memory unconditionally.
      @raw.value.memory0 = @store.host_instance.value.memory0 if @memories.empty?
    end

    # Registers *table* in the instance's table index space and ABI layout.
    private def add(table : Table) : Nil
      slot(@layout.tables, @tables.size).value = table.cell.as(Void*)
      @tables << table
    end

    # Registers *memory* in the instance's memory index space and ABI layout.
    private def add(memory : Memory) : Nil
      @raw.value.memory0 = memory.cell if @memories.empty?
      slot(@layout.memories, @memories.size).value = memory.cell.as(Void*)
      @memories << memory
    end

    # Registers *global* in the instance's global index space and ABI layout.
    private def add(global : Global) : Nil
      slot(@layout.globals, @globals.size).value = global.cell.as(Void*)
      @globals << global
    end

    # Registers *tag* in the instance's tag index space and ABI layout.
    private def add(tag : Tag) : Nil
      slot(@layout.tags, @tags.size).value = Pointer(Void).new(tag.object_id)
      @tags << tag
    end

    # Allocates and initializes all module-defined functions, memories, tags, tables, globals, and element segments.
    private def define(mod) : Nil
      mod.functions.each_with_index(@imported_functions.size) do |function, index|
        cell = function_pointer(index.to_u32)
        cell.value.type = @store.infos[@types[function.type_idx]]
        cell.value.code = @code.entry(index)
        cell.value.instance = @raw
        cell.value.index = index.to_u32
        cell.value.countdown = JIT::ModuleCode.countdown
      end
      mod.memories.each { |type| add(Memory.new(type.limits, @limits.max_memory_pages, claim, type.shared?)) }
      mod.tags.each do |tag|
        add(Tag.new(@store, mod.types.func_type(tag.type_idx), @types[tag.type_idx], @types))
      end
      mod.tables.each { |table| add(Table.new(table.table_type, @types, @store.infos, @limits.max_table_elements, claim, @store)) }
      mod.globals.each do |global|
        type = global.global_type
        cell = Global.new(type, @types, @store.infos, type.value_type.ref_type || type.thread_local? ? @store : nil)
        # Those of threads begin with zeros, which is what they have to be initialized to.
        evaluate(global.init, type.value_type, cell.cell.as(UInt64*)) unless type.thread_local?
        add(cell)
      end
      mod.tables.each_with_index(@tables.size - mod.tables.size) do |table, index|
        next unless init = table.init
        value = evaluate(init, table.table_type.elem_type)
        @tables[index].fill(0_u64, Pointer(Void).new(value), @tables[index].size)
      end
      mod.elements.each { |segment| @elements << Segment.new(references(segment)) }
    end

    # Accounts for one memory or table.
    private def claim : Space::Claim
      Space::Claim.new(@store.space, @limits.max_total_memory)
    end

    # Evaluates the reference expressions of element *segment* into a slice of raw pointers.
    private def references(segment : AST::Element) : Slice(Void*)
      # Declared functions are only of interest to validation.
      return Slice(Void*).empty if segment.mode.declarative?
      Slice(Void*).new(segment.init.size) do |i|
        Pointer(Void).new(evaluate(segment.init[i], segment.elem_type))
      end
    end

    # Copies active element segments into their target tables and drops them.
    private def initialize_tables(mod) : Nil
      mod.elements.each_with_index do |segment, i|
        next unless segment.mode.active?
        table = segment.table_idx || 0_u32
        offset = evaluate(segment.offset.not_nil!, @tables[table].type.index_type)
        Bulk.table_init(self, table, i.to_u32, offset, 0_u64, @elements[i].contents.size.to_u64)
        @elements[i].drop
      end
    end

    # Copies active data segments into their target memories and drops them.
    private def initialize_memories(mod) : Nil
      mod.data.each_with_index do |segment, i|
        next unless segment.mode.active?
        memory = segment.mem_idx || 0_u32
        offset = evaluate(segment.offset.not_nil!, @memories[memory].type.index_type)
        Work.spend(segment.init.size // 64)
        Bulk.memory_init(self, memory, i.to_u32, offset, 0_u64, segment.init.size.to_u64)
        @data[i].drop
      end
    end

    # Evaluates a single-slot constant expression *body* of *type* and returns its raw bits.
    private def evaluate(body : AST::Expression, type : Types::ValueType) : UInt64
      result = StaticArray(UInt64, 2).new(0_u64)
      evaluate(body, type, result.to_unsafe)
      result[0]
    end

    # Evaluates a constant expression to *result*, which has room for a vector.
    private def evaluate(body : AST::Expression, type : Types::ValueType, result : UInt64*) : Nil
      Work.spend(1)
      if body.size == 1
        case inst = body[0]
        when AST::I32ConstInstruction then return result.value = inst.value.to_u32!.to_u64
        when AST::I64ConstInstruction then return result.value = inst.value.to_u64!
        when AST::F32ConstInstruction then return result.value = inst.value.unsafe_as(UInt32).to_u64
        when AST::F64ConstInstruction then return result.value = inst.value.unsafe_as(UInt64)
        when AST::RefNullInstruction  then return result.value = 0_u64
        when AST::RefFuncInstruction  then return result.value = function_pointer(inst.func_idx).address
        when AST::VarInstruction
          if inst.opcode.global_get?
            return @globals[inst.index].load(result)
          end
        end
      end
      Activation.evaluate(@compiled.expression(body, type), @raw) do |slots|
        result.copy_from(slots, type.v128? ? 2 : 1)
      end
    end
  end
end
