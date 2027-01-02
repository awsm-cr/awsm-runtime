require "sync/rw_lock"

module Awsm::Runtime
  # :nodoc:
  #
  # Lets only one fiber at a time run in something, which is a `Store`.
  #
  # The fiber holds it from its first call until that returns, except while it is
  # suspended: `Fiber.suspend` gives everything up that the fiber holds and takes it
  # back afterwards. So fibers interleave exactly where they would if the program had
  # a single thread, namely when WebAssembly lets others run and when host functions
  # wait for something. Nothing is ever held while waiting, which rules out deadlocks
  # between fibers that use several stores in different order.
  module Exclusion
    @exclusion = Sync::RWLock.new(:unchecked)
    # What else the fiber holds that holds this. Only it may use this.
    @outer : Store?

    # Runs the block while no other fiber runs in this.
    def synchronize(fiber : Fiber = Fiber.current, & : -> T) : T forall T
      return yield if held_by?(fiber)
      take(fiber)
      begin
        yield
      ensure
        give_up(fiber)
      end
    end

    # Whether *fiber*, which must be the current one, holds this.
    def held_by?(fiber : Fiber) : Bool
      held = fiber.awsm_store
      while held
        return true if held.same?(self)
        held = held.outer
      end
      false
    end

    # Outer store held by the fiber before acquiring this one, if any.
    getter outer

    # Takes this for *fiber*, which must not hold it.
    #
    # May suspend the fiber, during which it holds nothing.
    protected def take(fiber : Fiber) : Nil
      if @exclusion.try_lock_write?
        link(fiber)
      elsif outer = fiber.awsm_store
        stores = outer.give_up_all(fiber)
        Exclusion.take_all(stores << self.as(Store), fiber)
      else
        @exclusion.lock_write
        link(fiber)
      end
    end

    # Must be what *fiber* took last.
    protected def give_up(fiber : Fiber) : Nil
      fiber.awsm_store = @outer
      @outer = nil
      @exclusion.unlock_write
    end

    # Pushes this store onto *fiber*'s chain of held stores.
    protected def link(fiber : Fiber) : Nil
      @outer = fiber.awsm_store
      fiber.awsm_store = self
    end

    # Runs the block, which suspends *fiber*, while it holds nothing. This must be
    # what it took last.
    def suspend(fiber : Fiber, & : ->) : Nil
      if @outer
        stores = give_up_all(fiber)
        begin
          yield
        ensure
          Exclusion.take_all(stores, fiber)
        end
      else
        give_up(fiber)
        begin
          yield
        ensure
          take(fiber)
        end
      end
    end

    # Returns what the fiber held, outermost first.
    protected def give_up_all(fiber : Fiber) : Array(Store)
      stores = [] of Store
      while held = fiber.awsm_store
        stores.unshift(held)
        held.give_up(fiber)
      end
      stores
    end

    # Takes several stores for a fiber that holds none.
    #
    # It only waits for one while it has no other. Merely having been told that it
    # is its turn for one while it waits for another could end in a deadlock too.
    protected def self.take_all(stores : Array(Store), fiber : Fiber) : Nil
      awaited = 0
      while busy = try_all(stores, awaited)
        awaited = busy
      end
      stores.each(&.link(fiber))
    end

    # Waits for the store at *awaited*, then takes the others if they are free.
    # Otherwise it has none, and returns the position of one that is not.
    private def self.try_all(stores : Array(Store), awaited : Int32) : Int32?
      stores[awaited].exclusion.lock_write
      stores.each_with_index do |store, i|
        next if i == awaited || store.exclusion.try_lock_write?
        stores.each_with_index { |taken, j| taken.exclusion.unlock_write if j < i || j == awaited }
        return i
      end
    end

    # Underlying unchecked read-write lock guarding exclusive access to this store.
    protected getter exclusion
  end

  # :nodoc:
  #
  # Something that belongs to a store and may only be used by whoever runs in it.
  #
  # What the host creates belongs to the first store that imports it. Until then
  # it has a lock of its own.
  module Owned
    @owner = Atomic(Store?).new(nil)
    @unowned : Sync::RWLock?

    # The store this belongs to, if any yet.
    def store? : Store?
      @owner.get(:acquire)
    end

    # Makes this belong to *store*. Returns false if it belongs to another one.
    # The block runs before anyone can use it in *store*, and may refuse too.
    def claim_for(store : Store, & : -> Bool) : Bool
      if owner = store?
        return owner.same?(store)
      end
      lock = @unowned || return false
      lock.write do
        if owner = store?
          next owner.same?(store)
        end
        next false unless yield
        @owner.set(store, :release)
        true
      end
    end

    # Whether several threads may use this at once, whatever they are doing in the
    # store. It then has to take care of that itself.
    abstract def shared? : Bool

    # Executes the block synchronized under the owning store (unless shared) or the pre-ownership lock.
    private def owned(& : -> T) : T forall T
      if store = store?
        return yield if shared?
        return store.synchronize { yield }
      end
      lock = @unowned
      return yield unless lock
      lock.lock_write
      # It may have been given to a store in the meantime.
      if store = store?
        lock.unlock_write
        return yield if shared?
        return store.synchronize { yield }
      end
      begin
        yield
      ensure
        lock.unlock_write
      end
    end
  end
end

class Fiber
  # :nodoc:
  # Store that this fiber runs in, the innermost if there are several.
  property awsm_store : Awsm::Runtime::Store?

  # :nodoc:
  # Lets go of everything that the block of the fiber refers to, once it has
  # ended. Schedulers remember hundreds of the last fibers they ran. If those had
  # worked on requests, all their stores and memories would remain.
  def awsm_forget : Nil
    @proc = Proc(Void).new { }
    @awsm_stack = nil
    @awsm_meter = nil
    @awsm_work = nil
  end

  # :nodoc:
  # See `Awsm::Runtime::Exclusion`. Everything that blocks a fiber ends up here.
  def self.suspend : Nil
    fiber = current
    fiber.awsm_forget if fiber.dead?
    if store = fiber.awsm_store
      store.suspend(fiber) { previous_def }
    else
      previous_def
    end
  end
end
