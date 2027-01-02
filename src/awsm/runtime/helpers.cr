module Awsm::Runtime
  # :nodoc:
  #
  # The functions that generated code calls, see `JIT::Helper`.
  #
  # Exceptions cannot pass through generated code, so everything here records
  # them in the `Activation` and returns a status instead.
  module Helpers
    # Compile-time registry mapping `JIT::Helper` names to their generated proc constants.
    private HELPERS = {} of Nil => Nil

    # Defines a helper. The body sees the calling *instance*, the *slots* with
    # operands and results, and the *immediate*. *status* is what it returns.
    private macro helper(name, status = 0, &body)
      {% HELPERS[name] = name.stringify.underscore.upcase.id %}
      {{name.stringify.underscore.upcase.id}} = ->(context : Abi::Context*, raw : Abi::Instance*, slots : UInt64*, immediate : UInt64) do
        activation = context.value.owner.as(Activation)
        begin
          instance = raw.value.owner.as(ModuleInstance)
          {{body.body}}
          {{status}}
        rescue error
          activation.fail(error)
          1
        end
      end
    end

    # Runtime helper that invokes a host function from generated code.
    CALL_HOST = ->(context : Abi::Context*, function : Abi::Function*, slots : UInt64*) do
      activation = context.value.owner.as(Activation)
      begin
        host = function.value.host.as(HostFunction)
        frame_end = (slots + host.frame_size).address
        if frame_end > context.value.stack_limit && !activation.grow_stack(frame_end)
          raise Traps.stack_overflow
        end
        activation.settle
        caller = context.value.caller
        activation.lend_stack(frame_end) do
          host.call(Caller.new(caller.null? ? nil : caller.value.owner.as(ModuleInstance?)), slots)
        end
        activation.grant
        0
      rescue error
        activation.fail(error)
        1
      end
    end

    # Runtime helper called when a function's instruction quantum expires to yield the fiber.
    YIELD = ->(context : Abi::Context*, instance : Abi::Instance*) do
      activation = context.value.owner.as(Activation)
      begin
        activation.yield_fiber
        0
      rescue error
        activation.fail(error)
        1
      end
    end

    # Runtime helper that grows the value stack soft limit to accommodate *address*.
    GROW_STACK = ->(context : Abi::Context*, address : UInt64) do
      activation = context.value.owner.as(Activation)
      if activation.grow_stack(address)
        0
      else
        activation.fail(Traps.stack_overflow)
        1
      end
    end

    # Runtime helper that lazily compiles a WebAssembly function on its first call.
    COMPILE = ->(context : Abi::Context*, raw : Abi::Instance*, index : UInt64) do
      instance = raw.value.owner.as(ModuleInstance)
      code = instance.code.compiled?(index.to_i32) || compile(instance) { instance.code.compile(index.to_i32) }
      set_code(instance.function_pointer(index.to_u32), code)
rescue error
  context.value.owner.as(Activation).fail(error)
  Pointer(Void).null
    end

    # Runtime helper that triggers tier-up optimization for a hot WebAssembly function.
    OPTIMIZE = ->(context : Abi::Context*, raw : Abi::Instance*, index : UInt64) do
      instance = raw.value.owner.as(ModuleInstance)
      function = instance.function_pointer(index.to_u32)
      unless later?(instance, function)
        optimized(function) { compile(instance) { instance.code.optimize(index.to_i32) } }
      end
      nil
    end

    # Runtime helper that performs on-stack replacement into an optimized loop entry.
    ENTER_LOOP = ->(context : Abi::Context*, raw : Abi::Instance*, place : UInt64) do
      instance = raw.value.owner.as(ModuleInstance)
      index = low(place)
      function = instance.function_pointer(index)
      entry = Pointer(Void).null
      unless later?(instance, function)
        optimized(function) do
          compile(instance) do
            entry = instance.code.enter_loop(index.to_i32, high(place)) || entry
            instance.code.optimize(index.to_i32)
          end
        end
        # Without a place to go on, there is no use in asking again soon.
        function.value.countdown = Int32::MAX if entry.null?
      end
      entry
    end

    # Runs a block that compiles a function, wherever there is enough stack.
    private def self.compile(instance : ModuleInstance, &block : -> T) : T forall T
      NativeStack.with(NativeStack::COMPILER) { instance.store.compile(instance.limits) { block.call } }
    end

    # Leaves it to another thread to optimize *function*, if possible. That does not count
    # as work of the program, so programs whose work is limited have to do it themselves.
    private def self.later?(instance : ModuleInstance, function : Abi::Function*) : Bool
      return false if instance.limits.max_compile_work
      # The other thread may change this as soon as it knows of the function.
      JIT::FunctionReference.set_countdown(function, JIT::ModuleCode.countdown)
      instance.code.optimize_later(function.value.index.to_i32, function)
    end

    # Yields to get the optimized code of *function*.
    private def self.optimized(function : Abi::Function*, & : -> Void*) : Nil
      # If this fails, it need not be tried again soon.
      function.value.countdown = Int32::MAX
      set_code(function, yield)
      # Loops that already run have baseline code still.
      function.value.countdown = JIT::ModuleCode.countdown
    rescue
      # The baseline code keeps working.
    end

    # Runtime helper that records a trap if needed and unwinds frames looking for an exception handler.
    UNWIND = ->(context : Abi::Context*, code : UInt64, position : UInt64, pc : UInt64, frame : UInt64*) do
      activation = context.value.owner.as(Activation)
      trap = JIT::TrapCode.new(code.to_u32!)
      activation.fail(Traps.for(trap)) unless trap.pending?
      activation.unwind(position.to_u32!, pc, frame) ? 1 : 0
    end

    # Returns the position of the access at *pc*. The context has the quantum only if
    # none of the saved *registers* does.
    FAULT = ->(context : Abi::Context*, pc : UInt64, registers : UInt64*) do
      position, quantum = JIT::ModuleCode.find_access(pc)
      context.value.quantum = registers[quantum].to_i64! if quantum > 0
      position.to_u64
    end

    # Atomically updates *function*'s entry pointer to *code* and returns *code*.
    private def self.set_code(function : Abi::Function*, code : Void*) : Void*
      JIT::FunctionReference.set_code(function, code)
      code
    end

    # Extracts the lower 32 bits of a packed helper *immediate*.
    private def self.low(immediate : UInt64) : UInt32
      immediate.to_u32!
    end

    # Extracts the upper 32 bits of a packed helper *immediate*.
    private def self.high(immediate : UInt64) : UInt32
      (immediate >> 32).to_u32!
    end

    # :section: Memories

    helper MemoryGrow do
      memory = instance.memories[immediate]
      # The error value has the width of an address.
      slots[0] = memory.grow(slots[0]) || (memory.type.memory64? ? UInt64::MAX : UInt32::MAX.to_u64)
    end

    helper MemoryCopy do
      Bulk.memory_copy(instance.memories[low(immediate)], instance.memories[high(immediate)], slots[0], slots[1], slots[2])
      activation.charge(slots[2], :bytes)
    end

    helper MemoryFill do
      Bulk.memory_fill(instance.memories[immediate], slots[0], slots[1].to_u8!, slots[2])
      activation.charge(slots[2], :bytes)
    end

    helper MemoryInit do
      Bulk.memory_init(instance, low(immediate), high(immediate), slots[0], slots[1], slots[2])
      activation.charge(slots[2], :bytes)
    end

    helper DataDrop do
      instance.data[immediate].drop
    end

    # The operands are those of the instructions, and then the offset.
    helper MemoryWait do
      memory = instance.memories[low(immediate)]
      opcode = AST::AtomicOpcode.new(high(immediate))
      size = opcode.access_size.not_nil!
      address = atomic_address(memory, slots[0], slots[3], size)
      expected = slots[1]
      cell = memory.at(address, size)
      waiters = memory.waiters || raise Traps.for(JIT::TrapCode::UnsharedWait)
      slots[0] = activation.wait(waiters, address, slots[2].to_i64!) { ControlWord.equal?(cell, size, expected) }
    end

    helper MemoryNotify do
      memory = instance.memories[low(immediate)]
      address = atomic_address(memory, slots[0], slots[2], 4)
      memory.at(address, 4)
      slots[0] = memory.waiters.try(&.notify(address, slots[1].to_u32!)) || 0_u64
    end

    # Adds the static *offset* to an address, which has to be aligned to *size*.
    private def self.atomic_address(memory : Memory, address : UInt64, offset : UInt64, size : Int32) : UInt64
      effective = address &+ offset
      raise Traps.for(JIT::TrapCode::UnalignedAtomic) unless effective % size == 0
      raise Traps.for(JIT::TrapCode::MemoryOutOfBounds) if effective < address
      effective
    end

    # :section: Tables

    helper TableGrow do
      table = instance.tables[immediate]
      old = table.grow(slots[1], Pointer(Void).new(slots[0]))
      slots[0] = old || (table.type.memory64? ? UInt64::MAX : UInt32::MAX.to_u64)
      activation.charge(slots[1], :references) if old
    end

    helper TableFill do
      instance.tables[immediate].fill(slots[0], Pointer(Void).new(slots[1]), slots[2])
      activation.charge(slots[2], :references)
    end

    helper TableCopy do
      Bulk.table_copy(instance.tables[low(immediate)], instance.tables[high(immediate)], slots[0], slots[1], slots[2])
      activation.charge(slots[2], :references)
    end

    helper TableInit do
      Bulk.table_init(instance, low(immediate), high(immediate), slots[0], slots[1], slots[2])
      activation.charge(slots[2], :references)
    end

    helper ElemDrop do
      instance.elements[immediate].drop
    end

    # :section: Objects

    helper StructNew do
      slots[0] = Objects.struct(instance, immediate.to_u32).address
      activation.charge(instance.compiled.info.struct_layout(immediate.to_u32).size.to_u64, :bytes)
    end

    helper ArrayNew do
      type = immediate.to_u32
      storage = instance.compiled.info.element_storage(type)
      size = slots[storage.b128? ? 2 : 1].to_u32
      array = Objects.array(instance, type, size)
      Objects.fill(array, storage, 0_u32, slots, size)
      slots[0] = array.address
      activation.charge(size.to_u64 << storage.shift, :bytes)
    end

    helper ArrayNewDefault do
      size = slots[0]
      slots[0] = Objects.array(instance, immediate.to_u32, size.to_u32).address
      activation.charge(size << instance.compiled.info.element_storage(immediate.to_u32).shift, :bytes)
    end

    helper ArrayNewData do
      type = low(immediate)
      size = slots[1].to_u32
      bytes = size.to_u64 << instance.compiled.info.element_storage(type).shift
      data, count = Bulk.data(instance, high(immediate), slots[0], bytes)
      array = Objects.array(instance, type, size)
      (array + 1).as(UInt8*).copy_from(data, count)
      slots[0] = array.address
      activation.charge(bytes, :bytes)
    end

    helper ArrayNewElem do
      size = slots[1].to_u32
      elements, count = Bulk.elements(instance, high(immediate), slots[0], size.to_u64)
      array = Objects.array(instance, low(immediate), size)
      (array + 1).as(Void**).copy_from(elements, count)
      slots[0] = array.address
      activation.charge(size.to_u64, :references)
    end

    helper ArrayFill do
      storage = instance.compiled.info.element_storage(immediate.to_u32)
      count = slots[storage.b128? ? 4 : 3]
      Objects.fill(Pointer(Abi::ArrayObject).new(slots[0]), storage, slots[1].to_u32, slots + 2, count.to_u32)
      activation.charge(count << storage.shift, :bytes)
    end

    helper ArrayCopy do
      storage = JIT::Storage.new(immediate.to_u32)
      count = slots[4].to_u32
      target, room = Objects.elements(Pointer(Abi::ArrayObject).new(slots[0]), storage, slots[1].to_u32, count)
      source, bytes = Objects.elements(Pointer(Abi::ArrayObject).new(slots[2]), storage, slots[3].to_u32, count)
      shared = {slots[0], slots[2]}.any? { |array| TypeInfos.shared?(Pointer(Abi::ObjectHeader).new(array).value.type) }
      shared ? Cells.copy(target, source, room & bytes, storage) : target.move_from(source, room & bytes)
      activation.charge(count.to_u64 << storage.shift, :bytes)
    end

    helper ArrayInitData do
      storage = instance.compiled.info.element_storage(low(immediate))
      count = slots[3].to_u32
      target, bytes = Objects.elements(Pointer(Abi::ArrayObject).new(slots[0]), storage, slots[1].to_u32, count)
      data, bytes = Bulk.data(instance, high(immediate), slots[2], bytes)
      shared = TypeInfos.shared?(Pointer(Abi::ObjectHeader).new(slots[0]).value.type)
      shared ? Cells.write(target, data, bytes, storage) : target.copy_from(data, bytes)
      activation.charge(count.to_u64 << storage.shift, :bytes)
    end

    helper ArrayInitElem do
      count = slots[3].to_u32
      target, bytes = Objects.elements(Pointer(Abi::ArrayObject).new(slots[0]), JIT::Storage::B64, slots[1].to_u32, count)
      elements, copied = Bulk.elements(instance, high(immediate), slots[2], bytes // sizeof(Void*))
      shared = TypeInfos.shared?(Pointer(Abi::ObjectHeader).new(slots[0]).value.type)
      shared ? Cells.copy(target.as(Void**), elements, copied) : target.as(Void**).copy_from(elements, copied)
      activation.charge(count.to_u64, :references)
    end

    # :section: Exceptions

    helper Throw, status: 1 do
      tag = instance.tags[immediate]
      size = JIT::Layout.size(tag.type.params)
      exception = Exceptions.allocate(tag, size, instance.limits.max_object_memory)
      (exception + 1).as(UInt64*).copy_from(slots, size)
      Exceptions.publish(exception)
      activation.throw(exception)
    end

    helper ThrowRef, status: 1 do
      raise Traps.for(JIT::TrapCode::NullExceptionReference) if slots[0] == 0
      activation.throw(Pointer(Abi::ExceptionObject).new(slots[0]))
    end

    # :section: Globals

    helper VectorGet do
      instance.globals[immediate].load(slots)
    end

    helper VectorSet do
      instance.globals[immediate].store(slots)
    end

    helper ThreadLocalNew do
      locals = instance.store.thread_locals
      offset = instance.globals[immediate].place.offset
      context.value.thread_locals = locals.grow(Fiber.current, offset, instance.limits.max_total_memory)
    end

    # :section: Managed wait queues

    helper QueueNew do
      slots[0] = WaitQueues.allocate(instance.store.infos, instance.store.object_memory, instance.limits.max_object_memory).address
    end

    # The timeout is on top, and the expected value below it.
    helper QueueWait do
      opcode, index, field = JIT::Helper.unpack_wait(immediate)
      cell, size = ControlWord.find(instance, opcode, index, field, slots)
      queue = opcode.struct_wait? || opcode.array_wait? ? slots[1] : slots[0]
      raise Traps.for(JIT::TrapCode::NullReference) if queue == 0
      top = opcode.array_wait? ? 4 : (opcode.global_wait? ? 2 : 3)
      expected = slots[top - 1]
      slots[0] = activation.wait(instance.store.wait_queues[queue], queue, slots[top].to_i64!) do
        ControlWord.equal?(cell, size, expected)
      end
    end

    helper QueueNotify do
      queue = slots[0]
      raise Traps.for(JIT::TrapCode::NullReference) if queue == 0
      slots[0] = instance.store.wait_queues[queue].notify(queue, slots[1].to_u32!)
    end

    # Addresses of helpers and stubs, for `JIT::Abi::Context#table`.
    class_getter table : Void** do
      table = Pointer(Void*).malloc(JIT::Helper.table_size)
      table[JIT::Helper::CallHost.value] = CALL_HOST.pointer
      table[JIT::Helper::Yield.value] = YIELD.pointer
      table[JIT::Helper::GrowStack.value] = GROW_STACK.pointer
      table[JIT::Helper::Compile.value] = COMPILE.pointer
      table[JIT::Helper::Optimize.value] = OPTIMIZE.pointer
      table[JIT::Helper::Unwind.value] = UNWIND.pointer
      {% for name, constant in HELPERS %}
        table[JIT::Helper::{{name}}.value] = {{constant}}.pointer
      {% end %}
      JIT::Stub.each { |stub| table[stub.table_index] = JIT::Stubs.address(stub) unless stub.fault? }
      table[JIT::Helper::Fault.value] = FAULT.pointer
      table[JIT::Helper::EnterLoop.value] = ENTER_LOOP.pointer
      table
    end
  end
end
