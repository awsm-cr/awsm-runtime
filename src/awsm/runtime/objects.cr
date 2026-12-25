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
      array = allocate(instance, type, sizeof(Abi::ArrayObject) + bytes, element.storage_type.as?(Types::ValueType).try(&.ref_type) != nil).as(Abi::ArrayObject*)
      array.value.size = size
      array
    end

    private def self.allocate(instance, type, size, references) : Void*
      # The type is kept alive by the store.
      object = references ? GC.malloc(size) : GC.malloc_atomic(size).tap { |memory| memory.as(UInt8*).clear(size) }
      object.as(Abi::ObjectHeader*).value.type = instance.type_info(type)
      object
    end

    # Writes *value*, one or two slots, to *count* elements.
    def self.fill(array : Abi::ArrayObject*, storage : JIT::Storage, index : UInt32, value : UInt64*, count : UInt32) : Nil
      target = elements(array, storage, index, count)
      case storage
      in .i8?   then Slice.new(target, count).fill(value[0].to_u8!)
      in .i16?  then target.as(UInt16*).to_slice(count).fill(value[0].to_u16!)
      in .b32?  then target.as(UInt32*).to_slice(count).fill(value[0].to_u32!)
      in .b64?  then target.as(UInt64*).to_slice(count).fill(value[0])
      in .b128? then count.times { |i| (target.as(UInt64*) + 2 * i).copy_from(value, 2) }
      end
    end

    # Pointer to *count* elements.
    def self.elements(array : Abi::ArrayObject*, storage : JIT::Storage, index : UInt32, count : UInt32) : UInt8*
      raise Traps.for(JIT::TrapCode::NullArrayReference) if array.null?
      size = array.value.size
      raise Traps.for(JIT::TrapCode::ArrayOutOfBounds) if index > size || count > size - index
      (array + 1).as(UInt8*) + (index.to_u64 << storage.shift)
    end
  end

  # :nodoc:
  module Exceptions
    # Allocates an exception with room for *slots* values.
    def self.allocate(tag : Tag, slots : Int32) : Abi::ExceptionObject*
      object = GC.malloc(sizeof(Abi::ExceptionObject) + slots * 8).as(Abi::ExceptionObject*)
      object.value.type = TypeInfos::EXCEPTION
      object.value.tag = Pointer(Void).new(tag.object_id)
      object
    end

    # The exception that WebAssembly sees when the host raises *error*.
    def self.allocate(error : WasmException) : Abi::ExceptionObject*
      tag = error.tag
      params = tag.type.params
      object = allocate(tag, JIT::Layout.size(params))
      Slots.write_all((object + 1).as(UInt64*), error.values, params, tag.types, tag.store.infos)
      object
    end

    # The error to raise for an exception that nothing catches.
    def self.error(object : Abi::ExceptionObject*) : WasmException
      tag = object.value.tag.as(Tag)
      WasmException.new(tag, Slots.read_all((object + 1).as(UInt64*), tag.type.params, tag.types))
    end
  end
end
