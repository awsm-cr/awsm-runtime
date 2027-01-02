require "sync/rw_lock"

module Awsm::Runtime
  # :nodoc:
  #
  # Fibers that wait for a `memory.atomic.notify` on a shared memory, whatever
  # store or thread they belong to, or for a `waitqueue.notify`.
  class Waiters
    # What `memory.atomic.wait32` and `wait64` return.
    enum Outcome
      Notified
      NotEqual
      TimedOut
    end

    # A waiting fiber. Whoever removes it from the queue sends one message, which
    # the channel has room for.
    private class Waiter
      # Buffered single-slot channel used to wake this waiting fiber.
      getter channel = Channel(Nil).new(1)
    end

    @queues = {} of UInt64 => Deque(Waiter)
    @lock = Sync::RWLock.new

    # Longer waits than this never time out. Operating systems reject timers that
    # are centuries away.
    private MAX_TIMEOUT = 365.days

    # Blocks the fiber, not its thread, until *address* is notified, *timeout* has
    # passed unless it is nil, or *interruption* is closed, which counts as a
    # timeout. If the block returns false, it does not wait at all. No
    # notification can happen between that decision and the start of the wait.
    def wait(address : UInt64, timeout : Time::Span?, interruption : Channel(Nil), & : -> Bool) : Outcome
      waiter = Waiter.new
      immediate = timeout == Time::Span.zero
      equal = @lock.write do
        (yield).tap { |equal| (@queues[address] ||= Deque(Waiter).new) << waiter if equal && !immediate }
      end
      return Outcome::NotEqual unless equal
      return Outcome::TimedOut if immediate

      # A notification that comes before the removal has counted this fiber.
      return Outcome::Notified if block(waiter.channel, timeout, interruption)
      remove(address, waiter) ? Outcome::TimedOut : Outcome::Notified
    end

    # Returns whether it was *notified* that ended the wait.
    private def block(notified : Channel(Nil), timeout : Time::Span?, interruption : Channel(Nil)) : Bool
      if timeout && timeout <= MAX_TIMEOUT
        select
        when notified.receive then true
        when interruption.receive? then false
        when timeout(timeout) then false
        end
      else
        select
        when notified.receive then true
        when interruption.receive? then false
        end
      end
    end

    # Wakes up to *count* fibers waiting for *address*, those that have waited the
    # longest first, and returns how many it were.
    def notify(address : UInt64, count : UInt32) : UInt64
      woken = [] of Waiter
      @lock.write do
        next unless queue = @queues[address]?
        while woken.size < count && (waiter = queue.shift?)
          woken << waiter
        end
        @queues.delete(address) if queue.empty?
      end
      woken.each(&.channel.send(nil))
      woken.size.to_u64
    end

    # Whether nothing is left of anyone who waited. Only for tests.
    def empty? : Bool
      @lock.read { @queues.empty? }
    end

    # Number of fibers that wait. Only for tests.
    def size : Int32
      @lock.read { @queues.each_value.sum(&.size) }
    end

    # Returns false if *waiter* was notified in the meantime.
    private def remove(address : UInt64, waiter : Waiter) : Bool
      @lock.write do
        next false unless queue = @queues[address]?
        found = queue.delete(waiter)
        @queues.delete(address) if queue.empty?
        found
      end
    end
  end
end
