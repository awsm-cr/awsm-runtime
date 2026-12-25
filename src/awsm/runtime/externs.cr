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
  #
  # If it holds references, it can only be used in one store.
  class Global
    include Owned

    getter type : Types::GlobalType
    # :nodoc:
    getter cell : Abi::Global*
    # :nodoc:
    # Meaning of type indices in `type`.
    getter types : Types::ResolvedTypes?

    def self.new(type : Types::GlobalType, value : Value) : Global
      new(type, nil, TypeInfos::NONE, nil).tap(&.write(value))
    end

    # :nodoc:
    def initialize(@type : Types::GlobalType, @types : Types::ResolvedTypes?, @infos : TypeInfos, store : Store?)
      if store
        @owner.set(store)
      elsif references?
        @unowned = Sync::RWLock.new
      end
      # `Pointer.malloc` would return memory that is not scanned for references,
      # because the struct has no pointers.
      @cell = GC.malloc(sizeof(Abi::Global)).as(Abi::Global*)
    end

    # The current value.
    def value : Value
      owned { read }
    end

    private def read : Value
      Slots.read(@cell.as(UInt64*), @type.value_type, @types)
    end

    private def references? : Bool
      !@type.value_type.ref_type.nil?
    end

    # Changes the value of a mutable global.
    def value=(value : Value) : Value
      raise Error::RuntimeError.new("Global is immutable") unless @type.mutable
      write(value)
    end

    protected def write(value : Value) : Value
      owned do
        Slots.check(value, @type.value_type, @types, @infos)
        Slots.write(@cell.as(UInt64*), value)
      end
      value
    end

    # :nodoc:
    # Prepares for being imported by an instance of *store*. Returns false if that
    # is not possible. Any number of stores can share a number.
    def join(store : Store) : Bool
      return true unless references?
      claim_for(store) do
        next false unless store.infos.include?(read)
        @infos = store.infos
        true
      end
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
  #
  # A table can only be used in one store: the first that imports it.
  class Table
    include Owned

    # :nodoc:
    getter cell : Abi::Table*
    # :nodoc:
    # Meaning of type indices in `type`.
    getter types : Types::ResolvedTypes?
    @capacity : UInt64

    # Creates a table filled with *value*, or null.
    def self.new(type : Types::TableType, value : Value? = nil) : Table
      table = new(type, nil, TypeInfos::NONE, ExecutionLimits.default.max_table_elements, Space::Claim.unlimited, nil)
      table.fill(0_u64, value, table.size) if value
      table
    end

    # :nodoc:
    def initialize(@type : Types::TableType, @types : Types::ResolvedTypes?, @infos : TypeInfos, @max_elements : UInt64,
                   @claim : Space::Claim, store : Store?)
      store ? @owner.set(store) : (@unowned = Sync::RWLock.new)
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
      owned do
        check(index.to_u64, 1_u64)
        read(index.to_u64)
      end
    end

    private def read(index : UInt64) : Value
      Slots.read((@cell.value.base + index).as(UInt64*), @type.elem_type, @types)
    end

    # :nodoc:
    # Prepares for being imported by an instance of *store*. Returns false if that
    # is not possible.
    def join(store : Store) : Bool
      claim_for(store) do
        next false unless size.times.all? { |index| store.infos.include?(read(index)) }
        @infos = store.infos
        true
      end
    end

    # Replaces the element at *index*.
    def []=(index : Int, value : Value) : Value
      fill(index.to_u64, value, 1_u64)
      value
    end

    # Adds *delta* elements and returns the old size, or nil if the table cannot
    # grow that much. New elements are null unless *value* is given.
    def grow(delta : Int, value : Value? = nil) : UInt64?
      owned do
        Slots.check(value, @type.elem_type, @types, @infos) if value
        next if delta < 0
        grow(delta.to_u64, value ? Pointer(Void).new(value.low_bits) : Pointer(Void).null)
      end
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
      owned do
        Slots.check(value, @type.elem_type, @types, @infos)
        fill(index, Pointer(Void).new(value.low_bits), count)
      end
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
