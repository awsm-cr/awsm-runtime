module Awsm::Runtime
  # :nodoc:
  #
  # Operations on ranges of memories, tables and segments.
  module Bulk
    def self.memory_fill(memory : Memory, address : UInt64, value : UInt8, size : UInt64) : Nil
      Intrinsics.memset(bytes(memory, address, size), value, size, is_volatile: false)
    end

    def self.memory_copy(target : Memory, source : Memory, to : UInt64, from : UInt64, size : UInt64) : Nil
      input = bytes(source, from, size)
      bytes(target, to, size).move_from(input, size)
    end

    def self.memory_init(instance : ModuleInstance, memory : UInt32, segment : UInt32, to : UInt64, from : UInt64, size : UInt64) : Nil
      target = bytes(instance.memories[memory], to, size)
      target.copy_from(data(instance, segment, from, size), size)
    end

    def self.table_copy(target : Table, source : Table, to : UInt64, from : UInt64, count : UInt64) : Nil
      input = source.elements(from, count)
      target.elements(to, count).move_from(input, count)
    end

    def self.table_init(instance : ModuleInstance, table : UInt32, segment : UInt32, to : UInt64, from : UInt64, count : UInt64) : Nil
      target = instance.tables[table].elements(to, count)
      elements = instance.elements[segment]
      out_of_bounds(:table) if from > elements.size || count > elements.size - from
      target.copy_from(elements.to_unsafe + from, count)
    end

    # Pointer to *size* bytes of a data segment.
    def self.data(instance : ModuleInstance, segment : UInt32, from : UInt64, size : UInt64) : UInt8*
      bytes = instance.data[segment]
      out_of_bounds(:memory) if from > bytes.size || size > bytes.size - from
      bytes.to_unsafe + from
    end

    # Pointer to *count* references of an element segment.
    def self.elements(instance : ModuleInstance, segment : UInt32, from : UInt64, count : UInt64) : Void**
      elements = instance.elements[segment]
      out_of_bounds(:table) if from > elements.size || count > elements.size - from
      elements.to_unsafe + from
    end

    private def self.bytes(memory : Memory, address : UInt64, size : UInt64) : UInt8*
      cell = memory.cell.value
      out_of_bounds(:memory) if address > cell.size || size > cell.size - address
      cell.base + address
    end

    private enum Space
      Memory
      Table
    end

    private def self.out_of_bounds(space : Space) : NoReturn
      raise Traps.for(space.memory? ? JIT::TrapCode::MemoryOutOfBounds : JIT::TrapCode::TableOutOfBounds)
    end
  end
end
