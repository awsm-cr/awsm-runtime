module Awsm::Runtime
  # :nodoc:
  #
  # Counts the garbage collected memory that the objects of a store take.
  #
  # The collector does not tell when it frees an object. So this adds up what is
  # allocated, as if nothing was ever freed, and measures what is really in use
  # only when that reaches the limit.
  class ObjectMemory
    # Bytes in use at the last measurement, and allocated since.
    @used = Atomic(UInt64).new(0_u64)
    # Bytes that may be in use without asking *claim* for more.
    @granted = Atomic(UInt64).new(UInt64::MAX)
    # Times that the memory in use was measured.
    @surveys = Atomic(UInt32).new(0_u32)
    @lock = Sync::RWLock.new

    # Asks for so much at a time.
    private CHUNK = 1_u64 << 20

    # *claim* has to agree as well.
    def initialize(@infos : TypeInfos, @claim : Space::Claim? = nil)
      @granted.set(0_u64) if @claim
    end

    # Accounts for *size* more bytes. Traps if the store would exceed *limit*.
    def reserve(size : UInt64, limit : UInt64) : Nil
      surveys = @surveys.get
      return if @used.add(size) + size <= Math.min(limit, @granted.get)
      @lock.write do
        # Another thread may have measured in the meantime, and missed this.
        total = @surveys.get == surveys ? @used.get : @used.add(size) + size
        return if total <= limit && granted?(total)
        @surveys.add(1)
        @used.set(0_u64)
        live = measure
        shrink(live + size)
        # Without room for a while, every allocation would have to measure again.
        if live + size > limit - limit // 8 || !granted?(live + size)
          @used.add(live)
          raise Error::Trap.new("out of garbage collected memory")
        end
        @used.add(live + size)
      end
    end

    # Makes sure that *total* bytes may be in use.
    private def granted?(total : UInt64) : Bool
      granted = @granted.get
      return true if total <= granted || !(claim = @claim)
      missing = total - granted
      added = {Math.max(missing, CHUNK), missing}.find { |amount| claim.grow(amount) } || return false
      @granted.add(added)
      true
    end

    # Gives back most of what is not needed for *total* bytes.
    private def shrink(total : UInt64) : Nil
      claim = @claim || return
      spare = @granted.get
      return if spare <= total + CHUNK
      spare -= total + CHUNK
      @granted.sub(spare)
      claim.shrink(spare)
    end

    {% if flag?(:gc_none) %}
      # Nothing is ever freed.
      private def measure : UInt64
        UInt64::MAX // 2
      end
    {% else %}
      # What `visit` needs, which must not allocate.
      private class Survey
        getter types : Set(UInt64)
        property bytes = 0_u64

        def initialize(@types)
        end
      end

      # Bytes that the objects of the store take which cannot be freed.
      private def measure : UInt64
        survey = Survey.new(@infos.addresses)
        GC.collect
        LibGC.call_with_alloc_lock(->(data : Void*) do
          LibGC.enumerate_reachable_objects_inner(->ObjectMemory.visit(Void*, LibC::SizeT, Void*), data)
          Pointer(Void).null
        end, survey.as(Void*))
        survey.bytes
      end

      # The collector has other memory too, but only objects begin with the
      # address of a type.
      protected def self.visit(object : Void*, size : LibC::SizeT, data : Void*) : Nil
        survey = data.as(Survey)
        survey.bytes += size if size >= 8 && survey.types.includes?(object.as(UInt64*).value)
      end
    {% end %}
  end
end

{% unless flag?(:gc_none) %}
  # :nodoc:
  lib LibGC
    fun call_with_alloc_lock = GC_call_with_alloc_lock(function : Void* -> Void*, data : Void*) : Void*
    fun enumerate_reachable_objects_inner = GC_enumerate_reachable_objects_inner(visit : Void*, LibC::SizeT, Void* ->, data : Void*)
  end
{% end %}
