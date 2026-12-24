require "json"

# Core WebAssembly runtime types for linking and resolving module imports.
#
# ```
# linker = Awsm::Runtime::Linker.new
# linker.define_func_i32_i32("env", "double") { |x| x * 2 }
# ```
module Awsm::Runtime
  # Manages host-provided and cross-module imports for WebAssembly module instantiation.
  #
  # `Linker` maps `(module_name, name)` pairs to runtime import values (functions,
  # tables, memories, or globals) and can instantiate `AST::Module` objects against
  # a `Store`. All `define_*` methods return `self` for fluent chaining.
  #
  # ```
  # store = Awsm::Runtime::Store.new
  # linker = Awsm::Runtime::Linker.new
  #
  # linker
  #   .define_func_i32("env", "log") { |x| puts x }
  #   .define_func_i32_i32__i32("env", "add") { |a, b| a + b }
  #
  # instance = linker.instantiate(store, wasm_module)
  # ```
  class Linker
    # Union of all runtime instance types that can be registered as module imports.
    alias ImportValue = Store::FunctionInstance | Store::TableInstance | Memory | Store::GlobalInstance

    @imports : Hash(String, Hash(String, ImportValue))

    # Creates a new empty `Linker` with no registered imports.
    def initialize
      @imports = {} of String => Hash(String, ImportValue)
    end

    # Serializes the registered import module and item names to JSON.
    #
    # Parameters:
    # - `json`: The `JSON::Builder` to write into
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

    # Registers a host function callback under `(module_name, name)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace (e.g., `"env"` or `"wasi_snapshot_preview1"`)
    # - `name`: Import function name
    # - `func_type`: WebAssembly function signature (`Types::FuncType`)
    # - `&block`: Callback invoked with argument `Array(Value)` and returning result `Array(Value)`
    #
    # Returns `self` for method chaining.
    #
    # ```
    # sig = Awsm::Types::FuncType.new(
    #   Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
    #   Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
    # )
    # linker.define_function("env", "inc", sig) { |args| [Awsm::Value.i32(args[0].as_i32 + 1)] }
    # ```
    def define_function(module_name : String, name : String, func_type : Types::FuncType, &block : Array(Value) -> Array(Value)) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      callback = ->(args : Array(Value)) { block.call(args) }
      host_func = Store::HostFunction.new(func_type, callback)
      module_imports[name] = host_func
      self
    end

    # Defines a host function whose block also receives the `Caller`, giving it
    # access to the calling instance's memory. Exceptions raised in the block
    # propagate unchanged to whoever called into the guest.
    #
    # ```
    # linker.define_host_function("env", "size", type) do |caller, _args|
    #   [Awsm::Value.i32(caller.memory?.try(&.size.to_i32) || 0)]
    # end
    # ```
    def define_host_function(module_name : String, name : String, func_type : Types::FuncType, &block : Caller, Array(Value) -> Array(Value)) : self
      define_function(module_name, name, Store::HostFunction.new(func_type, block))
    end

    # Registers an existing `Store::FunctionInstance` (such as another module's exported
    # function or a pre-built `Store::HostFunction`) under `(module_name, name)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import function name
    # - `func`: Existing function instance to bind
    #
    # Returns `self` for method chaining.
    def define_function(module_name : String, name : String, func : Store::FunctionInstance) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = func
      self
    end

    # Convenience method to register a host function with signature `(i32) -> (i32)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import function name
    # - `&block`: Callback taking an `Int32` and returning an `Int32`
    #
    # Returns `self` for method chaining.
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

    # Convenience method to register a host function with signature `(i32, i32) -> (i32)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import function name
    # - `&block`: Callback taking two `Int32` arguments and returning an `Int32`
    #
    # Returns `self` for method chaining.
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

    # Convenience method to register a host function with signature `(i32) -> ()`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import function name
    # - `&block`: Callback taking an `Int32` and returning `Nil`
    #
    # Returns `self` for method chaining.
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

    # Convenience method to register a host function with signature `() -> (i32)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import function name
    # - `&block`: Zero-argument callback returning an `Int32`
    #
    # Returns `self` for method chaining.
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

    # Registers a table import under `(module_name, name)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import table name
    # - `table`: The `Store::TableInstance` to provide
    #
    # Returns `self` for method chaining.
    def define_table(module_name : String, name : String, table : Store::TableInstance) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = table
      self
    end

    # Registers a linear memory import under `(module_name, name)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import memory name
    # - `memory`: The `Memory` instance to provide
    #
    # Returns `self` for method chaining.
    def define_memory(module_name : String, name : String, memory : Memory) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = memory
      self
    end

    # Registers a global variable import under `(module_name, name)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import global name
    # - `global`: The `Store::GlobalInstance` to provide
    #
    # Returns `self` for method chaining.
    def define_global(module_name : String, name : String, global : Store::GlobalInstance) : self
      module_imports = @imports[module_name] ||= {} of String => ImportValue
      module_imports[name] = global
      self
    end

    # Looks up a registered import value by module and item name.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import item name
    #
    # Returns the registered `ImportValue`, or `nil` if not found.
    def get(module_name : String, name : String) : ImportValue?
      @imports[module_name]?.try &.[name]?
    end

    # Returns `true` if an import is registered for `(module_name, name)`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    # - `name`: Import item name
    def has?(module_name : String, name : String) : Bool
      @imports[module_name]?.try(&.has_key?(name)) || false
    end

    # Returns all imports registered under `module_name`.
    #
    # Parameters:
    # - `module_name`: Import module namespace
    #
    # Returns a hash mapping item names to their `ImportValue` (empty if none exist).
    def module_imports(module_name : String) : Hash(String, ImportValue)
      @imports[module_name]? || {} of String => ImportValue
    end

    # Instantiates a parsed WebAssembly module using the imports registered in this linker.
    #
    # Parameters:
    # - `store`: Runtime `Store` that will own the instantiated entities
    # - `mod`: Parsed `AST::Module` to instantiate
    #
    # Returns the newly created `ModuleInstance`.
    # Raises `Error::ImportError` if a required import is missing or has an incompatible kind.
    #
    # ```
    # instance = linker.instantiate(store, mod)
    # results = instance.call("main", [] of Awsm::Value)
    # ```
    def instantiate(store : Store, mod : AST::Module) : ModuleInstance
      ModuleInstance.new(store, mod, self)
    end
  end
end
