require "json"

module Awsm::Runtime
  # Linker - manages host imports for WASM modules
  # Allows registering host functions that can be imported by WASM modules
  class Linker
    # Import value - can be a function, table, memory, or global
    alias ImportValue = Store::FunctionInstance | Store::TableInstance | Memory | Store::GlobalInstance

    @imports : Hash(String, Hash(String, ImportValue))

    def initialize
      @imports = {} of String => Hash(String, ImportValue)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "imports" do
          json.object do
            @imports.each do |module_name, functions|
              json.field module_name do
                json.array do
                  functions.each_key { |name| json.string(name) }
                end
              end
            end
          end
        end
      end
    end

    # Define a host function
    # Returns self for chaining
    def define_function(module_name : String, name : String, func_type : Types::FuncType, &block : Array(Value) -> Array(Value)) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      callback = ->(args : Array(Value)) { block.call(args) }
      host_func = Store::HostFunction.new(func_type, callback)
      module_imports[name] = host_func
      self
    end

    # Define an existing function instance (e.g., from another module's export)
    def define_function(module_name : String, name : String, func : Store::FunctionInstance) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = func
      self
    end

    # Convenience method for functions with specific signatures
    # For (i32) -> (i32)
    def define_func_i32_i32(module_name : String, name : String, &block : Int32 -> Int32) : self
      func_type = Types::FuncType.new(
        Types::ResultType.new([Types::ValueType::I32]),
        Types::ResultType.new([Types::ValueType::I32])
      )
      define_function(module_name, name, func_type) do |args|
        result = block.call(args[0].as_i32)
        [Value.i32(result)]
      end
    end

    # For (i32, i32) -> (i32)
    def define_func_i32_i32__i32(module_name : String, name : String, &block : Int32, Int32 -> Int32) : self
      func_type = Types::FuncType.new(
        Types::ResultType.new([Types::ValueType::I32, Types::ValueType::I32]),
        Types::ResultType.new([Types::ValueType::I32])
      )
      define_function(module_name, name, func_type) do |args|
        result = block.call(args[0].as_i32, args[1].as_i32)
        [Value.i32(result)]
      end
    end

    # For (i32) -> ()
    def define_func_i32(module_name : String, name : String, &block : Int32 -> Nil) : self
      func_type = Types::FuncType.new(
        Types::ResultType.new([Types::ValueType::I32]),
        Types::ResultType.new([] of Types::ValueType)
      )
      define_function(module_name, name, func_type) do |args|
        block.call(args[0].as_i32)
        [] of Value
      end
    end

    # For () -> (i32)
    def define_func__i32(module_name : String, name : String, &block : -> Int32) : self
      func_type = Types::FuncType.new(
        Types::ResultType.new([] of Types::ValueType),
        Types::ResultType.new([Types::ValueType::I32])
      )
      define_function(module_name, name, func_type) do |args|
        result = block.call
        [Value.i32(result)]
      end
    end

    # Define a table import
    def define_table(module_name : String, name : String, table : Store::TableInstance) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = table
      self
    end

    # Define a memory import
    def define_memory(module_name : String, name : String, memory : Memory) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = memory
      self
    end

    # Define a global import
    def define_global(module_name : String, name : String, global : Store::GlobalInstance) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = global
      self
    end

    # Get an import value
    def get(module_name : String, name : String) : ImportValue?
      @imports[module_name]?.try &.[name]?
    end

    # Check if an import exists
    def has?(module_name : String, name : String) : Bool
      @imports[module_name]?.try(&.has_key?(name)) || false
    end

    # Get all imports for a module
    def module_imports(module_name : String) : Hash(String, ImportValue)
      @imports[module_name]? || {} of String => ImportValue
    end

    # Instantiate a module with the imports from this linker
    def instantiate(store : Store, mod : AST::Module) : ModuleInstance
      ModuleInstance.new(store, mod, self)
    end
  end
end
