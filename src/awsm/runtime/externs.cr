module Awsm::Runtime
  # Something that can be imported and exported.
  alias Extern = Function | Table | Memory | Global | Tag

  # A global variable.
  #
  # ```
  # counter = Awsm::Runtime::Global.new(Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, true), Awsm::Value.i32(1))
  # counter.value = Awsm::Value.i32(2)
  # counter.value.as_i32 # => 2
  # ```
  class Global
    getter type : Types::GlobalType
    # :nodoc:
    getter cell : Abi::Global*
    # :nodoc:
    # Meaning of type indices in `type`.
    getter types : Types::ResolvedTypes?

    def self.new(type : Types::GlobalType, value : Value) : Global
      new(type, nil, TypeInfos::NONE).tap(&.initial_value=(value))
    end

    # :nodoc:
    def initialize(@type : Types::GlobalType, @types : Types::ResolvedTypes?, @infos : TypeInfos)
      # `Pointer.malloc` would return memory that is not scanned for references,
      # because the struct has no pointers.
      @cell = GC.malloc(sizeof(Abi::Global)).as(Abi::Global*)
    end

    # The current value.
    def value : Value
      Slots.read(@cell.as(UInt64*), @type.value_type, @types)
    end

    # Changes the value of a mutable global.
    def value=(value : Value) : Value
      raise Error::RuntimeError.new("Global is immutable") unless @type.mutable
      self.initial_value = value
    end

    # :nodoc:
    def initial_value=(value : Value) : Value
      Slots.check(value, @type.value_type, @types, @infos)
      Slots.write(@cell.as(UInt64*), value)
      value
    end
  end

  # A table of references.
  #
  # ```
  # table = Awsm::Runtime::Table.new(Awsm::Types::TableType.new(Awsm::Types::Limits.new(2, 4), Awsm::Types::ValueType::ExternRef))
  # table[0] = Awsm::Value.extern_ref(7)
  # table[0].as_extern_ref # => 7
  # table.grow(1)          # => 2
  # ```
  class Table
    # :nodoc:
    getter cell : Abi::Table*
    # :nodoc:
    # Meaning of type indices in `type`.
    getter types : Types::ResolvedTypes?
    @capacity : UInt64

    # Creates a table filled with *value*, or null.
    def self.new(type : Types::TableType, value : Value? = nil) : Table
      table = new(type, nil, TypeInfos::NONE, ExecutionLimits.default.max_table_elements, Space::Claim.unlimited)
      table.fill(0_u64, value, table.size) if value
      table
    end

    # :nodoc:
    def initialize(@type : Types::TableType, @types : Types::ResolvedTypes?, @infos : TypeInfos, @max_elements : UInt64,
                   @claim : Space::Claim)
      limits = @type.limits
      if limits.min > @max_elements
        raise Error::RuntimeError.new("Table of #{limits.min} elements exceeds the limit of #{@max_elements}")
      end
      @claim.grow!(limits.min * sizeof(Void*))
      @capacity = limits.min
      @cell = Pointer(Abi::Table).malloc(1)
      @cell.value.base = Pointer(Void*).malloc(limits.min)
      @cell.value.size = limits.min
    end

    # Type of the table, with its current size as minimum.
    def type : Types::TableType
      limits = @type.limits
      Types::TableType.new(Types::Limits.new(size, limits.max, limits.memory64?), @type.elem_type)
    end

    # Number of elements.
    def size : UInt64
      @cell.value.size
    end

    # Element at *index*.
    def [](index : Int) : Value
      check(index.to_u64, 1_u64)
      Slots.read((@cell.value.base + index).as(UInt64*), @type.elem_type, @types)
    end

    # Replaces the element at *index*.
    def []=(index : Int, value : Value) : Value
      fill(index.to_u64, value, 1_u64)
      value
    end

    # Adds *delta* elements and returns the old size, or nil if the table cannot
    # grow that much. New elements are null unless *value* is given.
    def grow(delta : Int, value : Value? = nil) : UInt64?
      Slots.check(value, @type.elem_type, @types, @infos) if value
      return if delta < 0
      grow(delta.to_u64, value ? Pointer(Void).new(value.low_bits) : Pointer(Void).null)
    end

    # :nodoc:
    def grow(delta : UInt64, word : Void*) : UInt64?
      old = size
      return if delta > Math.min(@type.limits.max || UInt64::MAX, @max_elements) &- old || old > @max_elements
      size = old + delta
      if size > @capacity
        capacity = Math.max(size, Math.min(@capacity * 2, @max_elements))
        return unless @claim.grow((capacity - @capacity) * sizeof(Void*))
        @capacity = capacity
        base = Pointer(Void*).malloc(@capacity)
        base.copy_from(@cell.value.base, old)
        @cell.value.base = base
      end
      fill(old, word, delta, size)
      @cell.value.size = size
      old
    end

    protected def fill(index : UInt64, value : Value, count : UInt64) : Nil
      Slots.check(value, @type.elem_type, @types, @infos)
      fill(index, Pointer(Void).new(value.low_bits), count)
    end

    # :nodoc:
    def fill(index : UInt64, word : Void*, count : UInt64, size : UInt64 = self.size) : Nil
      check(index, count, size)
      base = @cell.value.base + index
      count.times { |i| base[i] = word }
    end

    # :nodoc:
    def elements(index : UInt64, count : UInt64) : Void**
      check(index, count)
      @cell.value.base + index
    end

    private def check(index : UInt64, count : UInt64, size : UInt64 = self.size) : Nil
      raise Traps.for(JIT::TrapCode::TableOutOfBounds) if index > size || count > size - index
    end
  end

  # A kind of exception. Two tags are different even if their types are equal.
  class Tag
    # Function type whose parameters are the values exceptions carry.
    getter type : Types::FuncType
    # :nodoc:
    getter canonical : Types::CanonicalType
    # :nodoc:
    getter types : Types::ResolvedTypes

    # Creates a tag for the instances of *store*.
    def self.new(store : Store, type : Types::FuncType) : Tag
      types = store.registry.resolve(Types::TypeSection.new << type)
      new(store, type, types[0], types)
    end

    # :nodoc:
    getter store : Store

    # :nodoc:
    def initialize(@store, @type, @canonical, @types)
    end
  end
end
