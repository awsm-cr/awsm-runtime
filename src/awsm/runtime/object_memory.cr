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
    # Bytes in use at the last measurement.
    @live = 0_u64
    # Bytes that may be in use without asking *claim* for more.
    @granted = Atomic(UInt64).new(UInt64::MAX)
    # Times that the memory in use was measured.
    @surveys = Atomic(UInt32).new(0_u32)

    # Asks for so much at a time.
    private CHUNK = 1_u64 << 20

    # *claim* has to agree as well. *interruption* is closed to end a wait.
    def initialize(@infos : TypeInfos, @interruption : Channel(Nil), @claim : Space::Claim? = nil)
      @granted.set(0_u64) if @claim
    end

    # Accounts for *size* more bytes. Traps if the store would exceed *limit*.
    #
    # May suspend the fiber.
    def reserve(size : UInt64, limit : UInt64) : Nil
      surveys = @surveys.get
      return if @used.add(size) + size <= Math.min(limit, @granted.get)
      # Another thread may have measured in the meantime, and missed this.
      @used.add(size) unless @surveys.get == surveys
      loop do
        surveys = @surveys.get
        return if Survey.synchronize { fits?(@used.get, limit) }
        Survey.wait(self, surveys, @interruption)
        # The survey did not see this, which is yet to be allocated.
        # Without room for a while, every allocation would have to measure again.
        if @live + size > limit - limit // 8 || !Survey.synchronize { fits?(@live + size, limit) }
          raise Error::Trap.new("out of garbage collected memory")
        end
        @used.add(size)
      end
    end

    # Returns true if *total* bytes fit within both *limit* and the granted claim.
    private def fits?(total : UInt64, limit : UInt64) : Bool
      total <= limit && granted?(total)
    end

    # Whether the memory in use was measured since there had been *surveys*.
    protected def surveyed_since?(surveys : UInt32) : Bool
      @surveys.get != surveys
    end

    # Advances the survey counter, resets `@used`, and returns all type addresses owned by this store.
    protected def begin_survey : Set(UInt64)
      @surveys.add(1)
      @used.set(0_u64)
      @infos.addresses
    end

    # Records the measured *live* bytes after a survey and shrinks excess claimed budget.
    protected def finish_survey(live : UInt64) : Nil
      @live = live
      shrink(live)
      @used.add(live)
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
  end

  # :nodoc:
  #
  # Measures the memory of objects.
  #
  # That collects all garbage of the process and looks at every object in it, however
  # little the store that asks for it may use. So a store waits after a survey, for
  # some time that others can use, and one survey serves all stores that wait.
  module Survey
    # How many times longer than a survey takes others can run before the next one.
    private PAUSE = 3

    # Longest sleep, after which somebody else may have done the work.
    private NAP = 10.milliseconds

    @@lock = Sync::RWLock.new
    @@waiting = [] of ObjectMemory
    @@next = Time.instant

    # Executes the block while holding the global survey lock.
    def self.synchronize(& : -> T) : T forall T
      @@lock.write { yield }
    end

    # Returns once the memory of *asker* was measured since there had been *surveys* of
    # it. Raises `Interrupted` if *interruption* is closed.
    def self.wait(asker : ObjectMemory, surveys : UInt32, interruption : Channel(Nil)) : Nil
      synchronize { @@waiting << asker unless asker.surveyed_since?(surveys) || @@waiting.any?(&.same?(asker)) }
      until asker.surveyed_since?(surveys)
        pause = synchronize { turn unless asker.surveyed_since?(surveys) } || next
        select
        when interruption.receive?
          raise Interrupted.new
        when timeout(Math.min(pause, NAP))
        end
      end
    end

    # Measures if it is time for that, or tells how long it is until then.
    private def self.turn : Time::Span?
      now = Time.instant
      now < @@next ? @@next - now : run
    end

    # Runs a GC heap survey for all waiting `ObjectMemory` instances and schedules the next cooldown.
    private def self.run : Nil
      started = Time.instant
      asking, @@waiting = @@waiting, [] of ObjectMemory
      owners = {} of UInt64 => Int32
      asking.each_with_index do |memory, index|
        memory.begin_survey.each { |address| owners[address] = index }
      end
      live = Slice(UInt64).new(asking.size)
      measure(owners, live)
      asking.each_with_index { |memory, index| memory.finish_survey(live[index]) }
      now = Time.instant
      @@next = now + (now - started) * PAUSE
    end

    {% if flag?(:gc_none) %}
      # Nothing is ever freed.
      private def self.measure(owners : Hash(UInt64, Int32), live : Slice(UInt64)) : Nil
        live.fill(UInt64::MAX // 2)
      end
    {% else %}
      # What `visit` needs, which must not allocate.
      private class Count
        # Maps type-info addresses to indices in `live`.
        getter owners : Hash(UInt64, Int32)
        # Accumulated live byte totals per surveyed store.
        getter live : Slice(UInt64)
        # All types are at these addresses, which hardly anything else begins with.
        getter first : UInt64
        # Highest type-info address in `owners`, used for fast range filtering.
        getter last : UInt64

        # Initializes the survey context and precomputes the address bounds of *owners*.
        def initialize(@owners, @live)
          @first = @owners.min_of?(&.[0]) || UInt64::MAX
          @last = @owners.max_of?(&.[0]) || 0_u64
        end
      end

      # Adds up the bytes of objects which cannot be freed. Their first word is the
      # address of a type, which tells the index of the store in *live*.
      private def self.measure(owners : Hash(UInt64, Int32), live : Slice(UInt64)) : Nil
        GC.collect
        LibGC.call_with_alloc_lock(->(data : Void*) do
          LibGC.enumerate_reachable_objects_inner(->Survey.visit(Void*, LibC::SizeT, Void*), data)
          Pointer(Void).null
        end, Count.new(owners, live).as(Void*))
      end

      # The collector has other memory too, but only objects begin with the
      # address of a type.
      protected def self.visit(object : Void*, size : LibC::SizeT, data : Void*) : Nil
        return if size < 8
        count = data.as(Count)
        type = object.as(UInt64*).value
        return unless count.first <= type <= count.last
        index = count.owners[type]? || return
        count.live[index] += size
      end
    {% end %}
  end
end

{% unless flag?(:gc_none) %}
  # :nodoc:
  # Additional Boehm GC C bindings for enumerating reachable objects during surveys.
  lib LibGC
    fun call_with_alloc_lock = GC_call_with_alloc_lock(function : Void* -> Void*, data : Void*) : Void*
    fun enumerate_reachable_objects_inner = GC_enumerate_reachable_objects_inner(visit : Void*, LibC::SizeT, Void* ->, data : Void*)
  end
{% end %}
