require "./spec_helper"

private FOREVER = Channel(Nil).new

describe R::Waiters do
  it "tells a fiber that it was notified even if its time ran out before it could look" do
    waiters = R::Waiters.new
    first, second = Channel(R::Waiters::Outcome).new(1), Channel(R::Waiters::Outcome).new(1)
    spawn { first.send(waiters.wait(8_u64, 20.milliseconds, FOREVER) { true }) }
    until waiters.size == 1
      Fiber.yield
    end
    # Its queue remains because of this one.
    spawn { second.send(waiters.wait(8_u64, nil, FOREVER) { true }) }
    until waiters.size == 2
      Fiber.yield
    end
    counted = Channel(UInt64).new(1)
    spawn do
      sleep 19.milliseconds
      counted.send(waiters.notify(8_u64, 1_u32))
    end
    Fiber.yield
    # So that both timers have run out when the event loop looks.
    Crystal::System::Thread.sleep(40.milliseconds)
    notified = counted.receive + waiters.notify(8_u64, 1_u32)
    outcomes = [first.receive]
    select
    when outcome = second.receive then outcomes << outcome
    when timeout(5.seconds) then fail "The notification is lost"
    end
    outcomes.count(&.notified?).should eq notified
    waiters.empty?.should be_true
  end

  it "notifies as many as it says, whatever runs out at the same time" do
    waiters = R::Waiters.new
    context = Fiber::ExecutionContext::Parallel.new("waiters", 4)
    seen, woken = Atomic(Int64).new(0), Atomic(Int64).new(0)
    ended = Channel(Nil).new
    8.times do |id|
      context.spawn do
        2000.times do |round|
          if id < 5
            outcome = waiters.wait(8_u64, ((id * 7 + round) % 60).microseconds, FOREVER) { true }
            seen.add(1) if outcome.notified?
          else
            woken.add(waiters.notify(8_u64, 1_u32).to_i64)
            Fiber.yield if round % 3 == 0
          end
        end
        ended.send(nil)
      end
    end
    8.times { ended.receive }
    woken.get.should be > 0
    seen.get.should eq woken.get
    waiters.empty?.should be_true
  end
end
