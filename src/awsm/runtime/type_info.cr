module Awsm::Runtime
  # :nodoc:
  # Shorthand for the JIT runtime ABI structs.
  alias Abi = JIT::Abi

  # :nodoc:
  #
  # Runtime types of a store, in the form that generated code reads.
  class TypeInfos
    @lock = Sync::RWLock.new
    # Indexed by the number of the type.
    @infos = [] of Abi::TypeInfo*
    # For things of the host that no concrete type applies to.
    NONE = new

    # Type of all exceptions.
    getter exception : Abi::TypeInfo* = TypeInfos.allocate(JIT::ObjectKind::Exception, UInt64::MAX, [] of Abi::TypeInfo*, false)
    # Type of all managed wait queues, which are always shared.
    getter wait_queue : Abi::TypeInfo* = TypeInfos.allocate(JIT::ObjectKind::WaitQueue, UInt64::MAX, [] of Abi::TypeInfo*, true)

    # Returns the `Abi::TypeInfo` pointer for canonical *type*, allocating and
    # caching it along with its supertypes on first access.
    def [](type : Types::CanonicalType) : Abi::TypeInfo*
      known = @lock.read { @infos[type.id]? }
      return known if known && !known.null?
      supertypes = type.supertypes[0...-1].map { |supertype| self[supertype] }
      @lock.write do
        while @infos.size <= type.id
          @infos << Pointer(Abi::TypeInfo).null
        end
        kind = case type.kind
               in .function? then JIT::ObjectKind::Function
               in .struct?   then JIT::ObjectKind::Struct
               in .array?    then JIT::ObjectKind::Array
               end
        # Another thread may have been faster.
        @infos[type.id] = TypeInfos.allocate(kind, type.id.to_u64, supertypes, type.shared?) if @infos[type.id].null?
        @infos[type.id]
      end
    end

    # Whether the object or function that *value* refers to is of a type in here,
    # and so belongs to the store. Always true if it refers to neither.
    def include?(value : Value) : Bool
      return true if value.null?
      return true unless value.kind.func_ref? || value.kind.struct_ref? || value.kind.array_ref? || value.kind.exn_ref? || value.kind.wait_queue_ref?
      info = Pointer(Abi::ObjectHeader).new(value.low_bits).value.type
      info == @exception || info == @wait_queue || @lock.read { @infos[info.value.id]? } == info
    end

    # Addresses of all types so far.
    def addresses : Set(UInt64)
      addresses = Set{@exception.address, @wait_queue.address}
      @lock.read { @infos.each { |info| addresses << info.address unless info.null? } }
      addresses
    end

    # Whether objects of a type can be used by several threads at once. Generated
    # code never asks, so this follows what it knows about.
    def self.shared?(info : Abi::TypeInfo*) : Bool
      shared_flag(info).value != 0
    end

    # Returns a pointer to the trailing sharedness flag word stored after *info*'s ancestor table.
    private def self.shared_flag(info : Abi::TypeInfo*) : UInt64*
      (info + 1).as(UInt64*) + Math.max(info.value.depth + 1, JIT::MIN_ANCESTORS)
    end

    # Allocates and initializes an `Abi::TypeInfo` record with its ancestor table and shared flag.
    protected def self.allocate(kind, id, supertypes, shared) : Abi::TypeInfo*
      info = GC.malloc(sizeof(Abi::TypeInfo) + (Math.max(supertypes.size + 1, JIT::MIN_ANCESTORS) + 1) * 8).as(Abi::TypeInfo*)
      info.value.kind = kind.value
      info.value.depth = supertypes.size.to_u32
      info.value.id = id
      shared_flag(info).value = shared ? 1_u64 : 0_u64
      ancestors = (info + 1).as(Abi::TypeInfo**)
      supertypes.each_with_index { |supertype, i| ancestors[i] = supertype }
      ancestors[supertypes.size] = info
      info
    end

    # Whether objects of type *info* belong to *type*.
    def subtype?(info : Abi::TypeInfo*, type : Types::CanonicalType) : Bool
      return false if info.value.depth < type.depth
      (info + 1).as(Abi::TypeInfo**)[type.depth] == self[type]
    end
  end
end
