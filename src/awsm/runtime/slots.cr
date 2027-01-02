module Awsm::Runtime
  # :nodoc:
  #
  # Conversion between `Value`s and the 8-byte slots of generated code, and the
  # checks that keep values from the host well typed.
  module Slots
    # Raises `Error::TypeMismatch` unless all parameters and results are numbers.
    def self.check_numbers(type : Types::FuncType) : Nil
      {type.params, type.results}.each do |types|
        types.each { |value_type| raise Error::TypeMismatch.new("a number", value_type.to_s) if value_type.ref_type }
      end
    end

    # Reads a value of static type *type*.
    def self.read(slot : UInt64*, type : Types::ValueType, types : Types::ResolvedTypes?) : Value
      kind = null_kind(type, types)
      # Generated code may leave anything in the upper half of an f32.
      return Value.bits(kind, slot[0] & UInt32::MAX, 0_u64) if kind.f32?
      return Value.bits(kind, slot[0], kind.v128? ? slot[1] : 0_u64) unless kind.ref?
      word = slot[0]
      Value.reference(kind.any_ref? ? any_kind(word) : kind, word)
    end

    # Writes a value, which must be `accepts?`ed.
    def self.write(slot : UInt64*, value : Value) : Nil
      slot[0] = value.low_bits
      slot[1] = value.high_bits if value.kind.v128?
    end

    # Reads consecutive values.
    def self.read_all(slots : UInt64*, type : Types::ResultType, types : Types::ResolvedTypes?) : Array(Value)
      type.types.map do |value_type|
        read(slots, value_type, types).tap { slots += JIT::Layout.slots(value_type) }
      end
    end

    # Checks and writes consecutive values.
    def self.write_all(slots : UInt64*, values : Array(Value), type : Types::ResultType, types : Types::ResolvedTypes?, infos : TypeInfos) : Nil
      raise Error::WrongNumberOfArguments.new(type.size, values.size) unless type.size == values.size
      type.each_with_index do |value_type, i|
        check(values[i], value_type, types, infos)
        write(slots, values[i])
        slots += JIT::Layout.slots(value_type)
      end
    end

    # Raises unless *value* may be used where *type* is expected.
    def self.check(value : Value, type : Types::ValueType, types : Types::ResolvedTypes?, infos : TypeInfos) : Nil
      raise Error::TypeMismatch.new(type.to_s, value.kind.to_s.downcase) unless accepts?(value, type, types, infos)
      # Whoever made it for no store in particular checks when it gets one.
      return if !type.ref_type || infos.same?(TypeInfos::NONE) || infos.include?(value)
      raise Error::RuntimeError.new("the reference belongs to another store")
    end

    # Returns true if *value* conforms to WebAssembly *type* within *types* and *infos*.
    private def self.accepts?(value, type, types, infos) : Bool
      expected = null_kind(type, types)
      return value.kind == expected unless ref = type.ref_type
      return ref.nullable? && family(value.kind) == expected if value.null?
      return false unless family(value.kind) == expected
      if index = ref.heap_type.type_index
        return false unless value.kind.func_ref? || value.kind.struct_ref? || value.kind.array_ref?
        info = Pointer(Abi::ObjectHeader).new(value.low_bits).value.type
        return infos.subtype?(info, resolved(types)[index])
      end
      expects_shared = ref.heap_type.sharedness.try(&.shared?) || false
      return false unless shared?(value).in?(nil, expects_shared)
      case ref.heap_type.abstract_type.not_nil!
      in .func?, .extern?, .exn?, .any?, .wait_queue?              then true
      in .eq?                                                      then !value.kind.any_ref?
      in .i31?                                                     then value.kind.i31_ref?
      in .struct?                                                  then value.kind.struct_ref?
      in .array?                                                   then value.kind.array_ref?
      in .none?, .no_func?, .no_extern?, .no_exn?, .no_wait_queue? then false
      end
    end

    # Whether several threads may use what *value* refers to. Nil for what the host
    # defines the meaning of, and for numbers.
    private def self.shared?(value : Value) : Bool?
      word = value.low_bits
      case value.kind
      when .func_ref?, .struct_ref?, .array_ref?
        TypeInfos.shared?(Pointer(Abi::ObjectHeader).new(word).value.type)
      when .exn_ref?
        Pointer(Abi::ExceptionObject).new(word).value.tag.as(Tag).shared?
      when .extern_ref?
        # It may have been converted from an object.
        TypeInfos.shared?(Pointer(Abi::ObjectHeader).new(word).value.type) if word & 3 == 0
      when .wait_queue_ref? then true
      end
    end

    # Globals and tables that the host makes belong to no module.
    private def self.resolved(types : Types::ResolvedTypes?) : Types::ResolvedTypes
      types || raise Error::RuntimeError.new("a type of the host cannot refer to one that a module defines")
    end

    # Kind of the numbers of a type, or of its null.
    private def self.null_kind(type : Types::ValueType, types : Types::ResolvedTypes?) : Value::Kind
      return Value::Kind::I32 if type.i32?
      return Value::Kind::I64 if type.i64?
      return Value::Kind::F32 if type.f32?
      return Value::Kind::F64 if type.f64?
      return Value::Kind::V128 if type.v128?
      heap_type = type.ref_type!.heap_type
      if index = heap_type.type_index
        return resolved(types)[index].kind.function? ? Value::Kind::FuncRef : Value::Kind::AnyRef
      end
      case heap_type.abstract_type.not_nil!.top
      when .func?       then Value::Kind::FuncRef
      when .extern?     then Value::Kind::ExternRef
      when .exn?        then Value::Kind::ExnRef
      when .wait_queue? then Value::Kind::WaitQueueRef
      else                   Value::Kind::AnyRef
      end
    end

    # Kind of the value of a null reference to the same hierarchy.
    private def self.family(kind : Value::Kind) : Value::Kind
      kind.i31_ref? || kind.struct_ref? || kind.array_ref? ? Value::Kind::AnyRef : kind
    end

    # Kind of a word of the `any` hierarchy. Null and converted host references
    # are plain `AnyRef`s.
    private def self.any_kind(word : UInt64) : Value::Kind
      return Value::Kind::I31Ref if word.bit(0) == 1
      return Value::Kind::AnyRef if word == 0 || word.bit(1) == 1
      kind = Pointer(Abi::ObjectHeader).new(word).value.type.value.kind
      kind == JIT::ObjectKind::Struct.value ? Value::Kind::StructRef : Value::Kind::ArrayRef
    end
  end
end
