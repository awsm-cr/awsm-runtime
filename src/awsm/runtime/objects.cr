module Awsm::Runtime
  # :nodoc:
  #
  # Garbage collected structs and arrays.
  module Objects
    # Bytes that no array may exceed.
    MAX_SIZE = 1_u64 << 30

    # Allocates a struct whose fields are zero or null.
    def self.struct(instance : ModuleInstance, type : UInt32) : Void*
      layout = instance.compiled.info.struct_layout(type)
      allocate(instance, type, layout.size.to_u64, layout.references?)
    end

    # Allocates an array whose elements are zero or null.
    def self.array(instance : ModuleInstance, type : UInt32, size : UInt32) : Abi::ArrayObject*
      element = instance.compiled.info.types.section.array_type(type).element
      bytes = size.to_u64 << JIT::Storage.of(element.storage_type).shift
      raise Error::Trap.new("allocation size too large") if bytes > instance.limits.max_array_size
      array = allocate(instance, type, bytes + sizeof(Abi::ArrayObject), element.storage_type.as?(Types::ValueType).try(&.ref_type) != nil).as(Abi::ArrayObject*)
      array.value.size = size
      array
    end

    # Reserves object memory and allocates a zero-initialized GC object with its type header set.
    private def self.allocate(instance, type, size, references) : Void*
      instance.store.object_memory.reserve(size, instance.limits.max_object_memory)
      # The type is kept alive by the store.
      object = references ? GC.malloc(size) : GC.malloc_atomic(size).tap { |memory| memory.as(UInt8*).clear(size) }
      object.as(Abi::ObjectHeader*).value.type = instance.type_info(type)
      object
    end

    # Writes *value*, one or two slots, to *count* elements.
    def self.fill(array : Abi::ArrayObject*, storage : JIT::Storage, index : UInt32, value : UInt64*, count : UInt32) : Nil
      target, bytes = elements(array, storage, index, count)
      return Cells.fill(target, value, bytes, storage) if TypeInfos.shared?(array.value.type)
      count = bytes >> storage.shift
      case storage
      in .i8?   then Slice.new(target, count).fill(value[0].to_u8!)
      in .i16?  then target.as(UInt16*).to_slice(count).fill(value[0].to_u16!)
      in .b32?  then target.as(UInt32*).to_slice(count).fill(value[0].to_u32!)
      in .b64?  then target.as(UInt64*).to_slice(count).fill(value[0])
      in .b128? then count.times { |i| (target.as(UInt64*) + 2 * i).copy_from(value, 2) }
      end
    end

    # Pointer to *count* elements, and how many bytes they take.
    def self.elements(array : Abi::ArrayObject*, storage : JIT::Storage, index : UInt32, count : UInt32) : {UInt8*, UInt64}
      raise Traps.for(JIT::TrapCode::NullArrayReference) if array.null?
      size = array.value.size
      raise Traps.for(JIT::TrapCode::ArrayOutOfBounds) if index > size || count > size - index
      shift = storage.shift
      Asm::Speculation.range((array + 1).as(UInt8*), index.to_u64 << shift, count.to_u64 << shift, size.to_u64 << shift)
    end
  end

  # :nodoc:
  # Allocation and conversion helpers for WebAssembly exception objects.
  module Exceptions
    # Allocates an exception with room for *slots* values, if *limit* allows it.
    def self.allocate(tag : Tag, slots : Int32, limit : UInt64) : Abi::ExceptionObject*
      size = sizeof(Abi::ExceptionObject).to_u64 + slots * 8
      tag.store.object_memory.reserve(size, limit)
      object = GC.malloc(size).as(Abi::ExceptionObject*)
      object.value.type = tag.store.infos.exception
      object.value.tag = Pointer(Void).new(tag.object_id)
      object
    end

    # Makes the contents of an exception visible to every thread that will see a
    # reference to it, if there can be other threads.
    def self.publish(object : Abi::ExceptionObject*) : Nil
      Cells.publish if object.value.tag.as(Tag).shared?
    end

    # The exception that WebAssembly sees when the host raises *error*.
    def self.allocate(error : WasmException, limit : UInt64) : Abi::ExceptionObject*
      tag = error.tag
      params = tag.type.params
      object = allocate(tag, JIT::Layout.size(params), limit)
      Slots.write_all((object + 1).as(UInt64*), error.values, params, tag.types, tag.store.infos)
      publish(object)
      object
    end

    # The error to raise for an exception that nothing catches.
    def self.error(object : Abi::ExceptionObject*) : WasmException
      tag = object.value.tag.as(Tag)
      WasmException.new(tag, Slots.read_all((object + 1).as(UInt64*), tag.type.params, tag.types))
    end
  end
end
