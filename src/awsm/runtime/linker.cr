module Awsm::Runtime
  # :nodoc:
  # Conversions between values and Crystal's own types.
  module HostTypes
    # Maps each element type of tuple class *tuple* to its WebAssembly `Types::ValueType`.
    def self.of(tuple : T.class) : Array(Types::ValueType) forall T
      {% begin %}
        [{% for type in T.type_vars %} value_type({{type}}), {% end %}] of Types::ValueType
      {% end %}
    end

    # Maps a Crystal return type *type* (`Nil`, `Tuple`, or scalar) to WebAssembly result types.
    def self.results(type : T.class) : Array(Types::ValueType) forall T
      {% if T <= Tuple %}
        of(type)
      {% elsif T == Nil %}
        [] of Types::ValueType
      {% else %}
        [value_type(type)]
      {% end %}
    end

    # Converts a supported Crystal scalar type to its WebAssembly `Types::ValueType`.
    private def self.value_type(type : T.class) : Types::ValueType forall T
      {% if T == Int32 || T == UInt32 %}
        Types::ValueType::I32
      {% elsif T == Int64 || T == UInt64 %}
        Types::ValueType::I64
      {% elsif T == Float32 %}
        Types::ValueType::F32
      {% elsif T == Float64 %}
        Types::ValueType::F64
      {% elsif T == V128 %}
        Types::ValueType::V128
      {% else %} {% raise "A host function cannot use #{T}. Use Int32, UInt32, Int64, UInt64, Float32, Float64 or V128" %} {% end %}
    end

    # Extracts a Crystal value of type *type* from a WebAssembly *value*.
    def self.unwrap(value : Value, type : T.class) : T forall T
      {% if T == Int32 %}
        value.as_i32
      {% elsif T == UInt32 %}
        value.as_i32.to_u32!
      {% elsif T == Int64 %}
        value.as_i64
      {% elsif T == UInt64 %}
        value.as_i64.to_u64!
      {% elsif T == Float32 %}
        value.as_f32
      {% elsif T == Float64 %}
        value.as_f64
      {% else %} value.as_v128 {% end %}
    end

    # Converts a Crystal return value (`Nil`, `Tuple`, or scalar) into an array of WebAssembly `Value`s.
    def self.wrap(result) : Array(Value)
      case result
      when Nil   then [] of Value
      when Tuple then result.map { |value| value_of(value) }.to_a
      else            [value_of(result)]
      end
    end

    # Wraps a single Crystal scalar into a WebAssembly `Value`.
    private def self.value_of(value) : Value
      case value
      when Int32   then Value.i32(value)
      when UInt32  then Value.i32(value.to_i32!)
      when Int64   then Value.i64(value)
      when UInt64  then Value.i64(value.to_i64!)
      when Float32 then Value.f32(value)
      when Float64 then Value.f64(value)
      when V128    then Value.v128(value)
      else              raise "BUG: unexpected #{value.class}"
      end
    end
  end

  # Definitions to satisfy imports with, by module and name.
  #
  # ```
  # type = Awsm::Types::FuncType.new([Awsm::Types::ValueType::I32], [] of Awsm::Types::ValueType)
  # linker = Awsm::Runtime::Linker.new
  # linker.define_host_function("env", "print", type) do |caller, args|
  #   puts args[0].as_i32
  #   [] of Awsm::Value
  # end
  # linker.define_instance("math", math) # all exports of another instance
  # ```
  #
  # Defining a name again replaces its definition.
  class Linker
    # A host function, which becomes a `Function` for each store.
    private record HostDefinition, type : Types::FuncType, shared : Bool, callback : Caller, Array(Value) -> Array(Value)

    @definitions = {} of {String, String} => Extern | HostDefinition

    # Provides anything an instance exports or the host creates.
    def define(module_name : String, name : String, value : Extern) : self
      @definitions[{module_name, name}] = value
      self
    end

    # Provides a function of the host. The block gets the arguments, whose types
    # match *type*, and returns the results.
    #
    # An exception raised by the block passes through WebAssembly to whoever
    # called it, except for `WasmException`, which WebAssembly can catch.
    #
    # With *shared*, the function is a shared one, see `Function`, and several
    # threads may run the block at the same time.
    def define_host_function(module_name : String, name : String, type : Types::FuncType, *, shared : Bool = false, &callback : Caller, Array(Value) -> Array(Value)) : self
      @definitions[{module_name, name}] = HostDefinition.new(type, shared, callback)
      self
    end

    # Provides a function of the host, whose type follows from the proc.
    #
    # Parameters and results can be 32 and 64-bit integers and floats, and
    # `V128`. A proc returns `Nil` for no result, or a tuple for several.
    #
    # ```
    # linker.define("env", "add_ten", ->(x : Int32) { x + 10 })
    # linker.define("env", "log", ->(code : UInt32) { puts code })
    # ```
    def define(module_name : String, name : String, function : Proc(*T, R)) : self forall T, R
      type = Types::FuncType.new(HostTypes.of(T), HostTypes.results(R))
      define_host_function(module_name, name, type) do |_, args|
        HostTypes.wrap({% begin %}
          function.call({% for type, i in T.type_vars %} HostTypes.unwrap(args[{{i}}], {{type}}), {% end %})
        {% end %})
      end
    end

    # Provides everything that *instance* exports.
    def define_instance(module_name : String, instance : ModuleInstance) : self
      instance.exports.each { |name, value| define(module_name, name, value) }
      self
    end

    # :nodoc:
    # Types of the host functions defined for a module.
    def host_functions(module_name : String) : Hash(String, Types::FuncType)
      types = {} of String => Types::FuncType
      @definitions.each do |(mod, name), value|
        types[name] = value.type if mod == module_name && value.is_a?(HostDefinition)
      end
      types
    end

    # :nodoc:
    # What *import* refers to, unless it is a function defined by the host for
    # all stores.
    def extern?(import : AST::Import) : Extern?
      @definitions[{import.module_name, import.name}]?.as?(Extern)
    end

    # :nodoc:
    # Returns true if a definition exists for *import*.
    def defined?(import : AST::Import) : Bool
      @definitions.has_key?({import.module_name, import.name})
    end

    # :nodoc:
    # Finds the definition for *import*. Raises `Error::ImportError` if there is
    # none or its type does not match.
    def resolve(import : AST::Import, store : Store, types : Types::ResolvedTypes) : Extern
      value = @definitions[{import.module_name, import.name}]?
      fail(import, "unknown import") unless value
      if value.is_a?(HostDefinition)
        value = Function.new(store, value.type, shared: value.shared, &value.callback)
      end
      if (value.is_a?(Function) || value.is_a?(Tag)) && !value.store.same?(store)
        fail(import, "belongs to another store")
      end
      fail(import, "incompatible import type") unless matches?(value, import.descriptor, types)
      if (value.is_a?(Table) || value.is_a?(Global)) && !value.join(store)
        fail(import, "belongs to another store")
      end
      value
    end

    # Checks whether *value* satisfies the import descriptor *type* under *types*.
    private def matches?(value : Extern, type : AST::Import::Descriptor, types : Types::ResolvedTypes) : Bool
      case type
      in AST::Import::FunctionImport
        value.is_a?(Function) && value.canonical.subtype_of?(types[type.type_idx])
      in AST::Import::TableImport
        value.is_a?(Table) && (value.types || types).matches?(value.type, type.table_type, types)
      in AST::Import::MemoryImport
        value.is_a?(Memory) && types.matches?(value.type, type.mem_type)
      in AST::Import::GlobalImport
        value.is_a?(Global) && (value.types || types).matches?(value.type, type.global_type, types)
      in AST::Import::TagImport
        value.is_a?(Tag) && value.canonical.same?(types[type.tag_type.type_idx])
      end
    end

    # Raises `Error::ImportError` for *import* with *reason*.
    private def fail(import : AST::Import, reason : String) : NoReturn
      raise Error::ImportError.new(import.module_name, import.name, reason)
    end
  end
end
