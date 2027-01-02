require "./waiters"

module Awsm::Runtime
  # :nodoc:
  #
  # Managed wait queues of the shared-everything-threads proposal: objects without
  # contents. Who waits in one is kept here, by the address of the object, and only
  # as long as someone does. Whoever waits also refers to the object, which therefore
  # stays where it is.
  class WaitQueues
    # Keeps threads that use different queues out of each other's way.
    private PARTS = 16

    @parts = Array(Waiters).new(PARTS) { Waiters.new }

    # Allocates a queue.
    def self.allocate(infos : TypeInfos, memory : ObjectMemory, limit : UInt64) : Abi::WaitQueueObject*
      size = sizeof(Abi::WaitQueueObject).to_u64
      memory.reserve(size, limit)
      queue = GC.malloc_atomic(size).as(Abi::WaitQueueObject*)
      # The type is kept alive by the store.
      queue.value.type = infos.wait_queue
      queue
    end

    # Those who wait in the queue at *address*.
    def [](address : UInt64) : Waiters
      # Objects are at least 16 bytes apart.
      @parts[(address >> 4) % PARTS]
    end

    # Whether nothing is left of anyone who waited. Only for tests.
    def empty? : Bool
      @parts.all?(&.empty?)
    end

    # Number of fibers that wait. Only for tests.
    def size : Int32
      @parts.sum(&.size)
    end
  end

  # :nodoc:
  #
  # What a thread compares before it waits in a queue. Everything traps that would
  # trap when it is read, and also if no other thread could ever change it.
  module ControlWord
    # The address of what the operands in *slots* of an instruction refer to, and its
    # size in bytes. *instance* runs the instruction.
    def self.find(instance : ModuleInstance, opcode : AST::WaitQueueOpcode, index : UInt32, field : UInt32, slots : UInt64*) : {UInt8*, Int32}
      case opcode
      when .global_wait?
        global = instance.globals[index]
        check_shared(global.shared?, "global")
        {global.cell.as(UInt8*), JIT::Storage.of(global.type.value_type).size}
      when .table_wait?
        table = instance.tables[index]
        cell, _ = table.elements(slots[1], 1_u64)
        check_shared(table.shared?, "table")
        {cell.as(UInt8*), sizeof(Void*)}
      when .struct_wait? then struct_field(instance, index, field, slots[0])
      when .array_wait?  then element(instance, index, slots[0], slots[2].to_u32!)
      else
        memory = instance.memories[index]
        size = opcode.memory_wait32? ? 4 : 8
        raise Traps.for(JIT::TrapCode::UnalignedAtomic) unless slots[1] % size == 0
        cell = memory.at(slots[1], size)
        raise Traps.for(JIT::TrapCode::UnsharedWait) unless memory.type.shared?
        {cell, size}
      end
    end

    # Resolves the address and byte size of a shared struct field for `waitqueue.struct.wait`.
    private def self.struct_field(instance, index, field, address) : {UInt8*, Int32}
      raise Traps.for(JIT::TrapCode::NullStructReference) if address == 0
      check_shared(instance.types[index].shared?, "struct")
      storage = JIT::Storage.of(instance.types.section.struct_type(index).fields[field].storage_type)
      {Pointer(UInt8).new(address) + instance.compiled.info.struct_layout(index).offsets[field], storage.size}
    end

    # Resolves the address and byte size of a shared array element for `waitqueue.array.wait`.
    private def self.element(instance, index, address, position) : {UInt8*, Int32}
      storage = instance.compiled.info.element_storage(index)
      cell, _ = Objects.elements(Pointer(Abi::ArrayObject).new(address), storage, position, 1_u32)
      check_shared(instance.types[index].shared?, "array")
      {cell, storage.size}
    end

    # Raises a trap unless *shared* is true, naming *what* in the message.
    private def self.check_shared(shared : Bool, what : String) : Nil
      raise Error::Trap.new("expected shared #{what}") unless shared
    end

    # Whether *size* bytes at *cell* are *expected*.
    def self.equal?(cell : UInt8*, size : Int32, expected : UInt64) : Bool
      if size == 4
        Atomic::Ops.load(cell.as(UInt32*), :sequentially_consistent, true) == expected.to_u32!
      else
        Atomic::Ops.load(cell.as(UInt64*), :sequentially_consistent, true) == expected
      end
    end
  end
end
