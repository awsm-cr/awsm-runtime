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
  #
  # Any number of threads can use a *shared* global, of the
  # shared-everything-threads proposal, at the same time. `#value` and `#value=` are
  # atomic then, and sequentially consistent.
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

    # Whether several threads can use the global at the same time.
    def shared? : Bool
      @type.shared?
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
      @vector = Sync::RWLock.new if shared? && @type.mutable && @type.value_type.v128?
    end

    # Protects the two halves of a vector that several threads may use.
    @vector : Sync::RWLock?

    # :nodoc:
    # Copies the contents to *slots*, one or two.
    def load(slots : UInt64*) : Nil
      cell = @cell.as(UInt64*)
      if lock = @vector
        lock.read { slots.copy_from(cell, 2) }
      else
        slots[0] = shared? ? Cells.load(cell) : cell[0]
        slots[1] = cell[1] if @type.value_type.v128?
      end
    end

    # :nodoc:
    # Replaces the contents by *slots*, one or two.
    def store(slots : UInt64*) : Nil
      cell = @cell.as(UInt64*)
      if lock = @vector
        lock.write { cell.copy_from(slots, 2) }
      else
        shared? ? Cells.store(cell, slots[0]) : (cell[0] = slots[0])
        cell[1] = slots[1] if @type.value_type.v128?
      end
    end

    # The current value.
    def value : Value
      owned { read }
    end

    private def read : Value
      slots = StaticArray(UInt64, 2).new(0_u64)
      load(slots.to_unsafe)
      Slots.read(slots.to_unsafe, @type.value_type, @types)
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
        slots = StaticArray(UInt64, 2).new(0_u64)
        Slots.write(slots.to_unsafe, value)
        store(slots.to_unsafe)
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
  #
  # Any number of threads can use a *shared* table, of the
  # shared-everything-threads proposal, at the same time. Its elements never move,
  # so it cannot grow beyond the space reserved for it: `RESERVED_ELEMENTS`, its
  # initial size if that is more, or its maximum if that is less.
  class Table
    include Owned

    # :nodoc:
    getter cell : Abi::Table*
    # :nodoc:
    # Meaning of type indices in `type`.
    getter types : Types::ResolvedTypes?
    @capacity : UInt64
    # Held while a shared table grows.
    @growth : Sync::RWLock?

    # Elements that every shared table has room for if its limits allow it.
    RESERVED_ELEMENTS = 131072_u64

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
      reserve if shared?
      @cell = Pointer(Abi::Table).malloc(1)
      @cell.value.base = Pointer(Void*).malloc(@capacity)
      @cell.value.size = limits.min
    end

    # Makes room for growing, unless there is no space for it.
    private def reserve : Nil
      @growth = Sync::RWLock.new
      capacity = Math.min(RESERVED_ELEMENTS, Math.min(@type.limits.max || UInt64::MAX, @max_elements))
      return if capacity <= @capacity
      @capacity = capacity if @claim.grow((capacity - @capacity) * sizeof(Void*))
    end

    # Whether several threads can use the table at the same time.
    def shared? : Bool
      @type.shared?
    end

    # Type of the table, with its current size as minimum.
    def type : Types::TableType
      limits = @type.limits
      Types::TableType.new(Types::Limits.new(size, limits.max, limits.memory64?), @type.elem_type, shared?)
    end

    # Number of elements.
    def size : UInt64
      Cells.load(size_pointer)
    end

    private def size_pointer : UInt64*
      (@cell.as(UInt8*) + offsetof(Abi::Table, @size)).as(UInt64*)
    end

    # Element at *index*.
    def [](index : Int) : Value
      owned { read(index.to_u64) }
    end

    private def read(index : UInt64) : Value
      word = Cells.load(elements(index, 1_u64)[0].as(UInt64*))
      Slots.read(pointerof(word), @type.elem_type, @types)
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
      lock = @growth
      lock ? lock.write { grow_exclusively(delta, word) } : grow_exclusively(delta, word)
    end

    private def grow_exclusively(delta : UInt64, word : Void*) : UInt64?
      old = size
      return if delta > Math.min(@type.limits.max || UInt64::MAX, @max_elements) &- old || old > @max_elements
      size = old + delta
      if size > @capacity
        return if shared?
        capacity = Math.max(size, Math.min(@capacity * 2, @max_elements))
        return unless @claim.grow((capacity - @capacity) * sizeof(Void*))
        @capacity = capacity
        base = Pointer(Void*).malloc(@capacity)
        base.copy_from(@cell.value.base, old)
        @cell.value.base = base
      end
      fill(old, word, delta, size)
      # Whoever sees the new size sees the new elements.
      Cells.store(size_pointer, size)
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
      target, count = elements(index, count, size)
      return Cells.fill(target.as(UInt8*), pointerof(word).as(UInt64*), count * sizeof(Void*), JIT::Storage::B64) if shared?
      count.times { |i| target[i] = word }
    end

    # :nodoc:
    # Pointer to *count* elements, and *count*.
    def elements(index : UInt64, count : UInt64, size : UInt64 = self.size) : {Void**, UInt64}
      raise Traps.for(JIT::TrapCode::TableOutOfBounds) if index > size || count > size - index
      Asm::Speculation.range(@cell.value.base, index, count, size)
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
    #
    # Shared functions, of the shared-everything-threads proposal, can only throw
    # and catch exceptions with a *shared* tag.
    def self.new(store : Store, type : Types::FuncType, *, shared : Bool = false) : Tag
      types = store.registry.resolve(Types::TypeSection.new << Types::SubType.new(type, shared: shared))
      new(store, type, types[0], types)
    end

    # Whether shared functions can use the tag.
    def shared? : Bool
      @canonical.shared?
    end

    # :nodoc:
    getter store : Store

    # :nodoc:
    def initialize(@store, @type, @canonical, @types)
    end
  end
end
