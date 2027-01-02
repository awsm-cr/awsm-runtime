module Awsm::Runtime
  # :nodoc:
  #
  # Operations on ranges of memories, tables and segments. Every range is found by
  # `Asm::Speculation.range`, and only as long as what that returns.
  module Bulk
    # Fills *size* bytes of *memory* starting at *address* with *value*.
    def self.memory_fill(memory : Memory, address : UInt64, value : UInt8, size : UInt64) : Nil
      target, size = memory.range(address, size)
      Intrinsics.memset(target, value, size, is_volatile: false)
    end

    # Copies *size* bytes from *source* at *from* to *target* at *to*, handling overlapping ranges.
    def self.memory_copy(target : Memory, source : Memory, to : UInt64, from : UInt64, size : UInt64) : Nil
      input, size = source.range(from, size)
      output, size = target.range(to, size)
      output.move_from(input, size)
    end

    # Copies *size* bytes from data *segment* at *from* into *memory* of *instance* at *to*.
    def self.memory_init(instance : ModuleInstance, memory : UInt32, segment : UInt32, to : UInt64, from : UInt64, size : UInt64) : Nil
      output, size = instance.memories[memory].range(to, size)
      input, size = data(instance, segment, from, size)
      output.copy_from(input, size)
    end

    # Copies *count* elements from *source* at *from* to *target* at *to*, using atomic copies for shared tables.
    def self.table_copy(target : Table, source : Table, to : UInt64, from : UInt64, count : UInt64) : Nil
      input, count = source.elements(from, count)
      output, count = target.elements(to, count)
      return Cells.copy(output, input, count) if target.shared? || source.shared?
      output.move_from(input, count)
    end

    # Copies *count* elements from element *segment* at *from* into *table* of *instance* at *to*.
    def self.table_init(instance : ModuleInstance, table : UInt32, segment : UInt32, to : UInt64, from : UInt64, count : UInt64) : Nil
      output, count = instance.tables[table].elements(to, count)
      input, count = elements(instance, segment, from, count)
      return Cells.copy(output, input, count) if instance.tables[table].shared?
      output.copy_from(input, count)
    end

    # Pointer to *size* bytes of a data segment, and *size*.
    def self.data(instance : ModuleInstance, segment : UInt32, from : UInt64, size : UInt64) : {UInt8*, UInt64}
      range(instance.data[segment].contents, from, size, JIT::TrapCode::MemoryOutOfBounds)
    end

    # Pointer to *count* references of an element segment, and *count*.
    def self.elements(instance : ModuleInstance, segment : UInt32, from : UInt64, count : UInt64) : {Void**, UInt64}
      range(instance.elements[segment].contents, from, count, JIT::TrapCode::TableOutOfBounds)
    end

    # Bounds-checks *count* elements of *segment* starting at *from*, raising *trap* on overflow.
    private def self.range(segment : Slice(T), from : UInt64, count : UInt64, trap : JIT::TrapCode) : {Pointer(T), UInt64} forall T
      raise Traps.for(trap) if from > segment.size || count > segment.size - from
      Asm::Speculation.range(segment.to_unsafe, from, count, segment.size.to_u64)
    end
  end
end
