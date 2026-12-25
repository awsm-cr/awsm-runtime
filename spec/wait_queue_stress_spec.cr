require "./spec_helper"

private THREADS = 4

# Threads that wait for each other and notify each other. A wakeup that gets lost
# leaves one of them waiting for good.
private SOURCE = <<-WAT
  (module
    (type $run (shared (func (param i32 i32) (result i32))))
    (type $mutex (shared (struct (field $state (mut i32)) (field $queue (ref (shared waitqueue))))))
    (type $plain (shared (func)))
    (type $message (shared (struct (field $number i32))))
    (type $take (shared (func (result (ref $message)))))
    (type $give (shared (func (param (ref $message)))))

    (global $mutex (shared (ref $mutex)) (struct.new $mutex (i32.const 0) (waitqueue.new)))
    (global $count (shared mut i64) (i64.const 0))
    (global $slot (shared mut (ref null $message)) (ref.null $message))
    (global $full (shared (ref (shared waitqueue))) (waitqueue.new))
    (global $empty (shared (ref (shared waitqueue))) (waitqueue.new))
    (global $sum (shared mut i64) (i64.const 0))
    (global $mine (thread_local mut i64) (i64.const 0))
    (global $kept (thread_local mut (ref null $message)) (ref.null $message))
    (global $stop (shared mut i32) (i32.const 0))

    ;; 0 is free, 1 is taken, and 2 taken while others may wait.
    (func $lock (type $plain) (local $state i32)
      (local.set $state (struct.atomic.rmw.cmpxchg acqrel $mutex $state (global.get $mutex) (i32.const 0) (i32.const 1)))
      (block $taken (loop $again
        (br_if $taken (i32.eqz (local.get $state)))
        (if (i32.or (i32.eq (local.get $state) (i32.const 2))
                    (struct.atomic.rmw.cmpxchg acqrel $mutex $state (global.get $mutex) (i32.const 1) (i32.const 2)))
          (then (drop (struct.wait $mutex $state (global.get $mutex) (struct.get $mutex $queue (global.get $mutex)) (i32.const 2) (i64.const -1)))))
        (local.set $state (struct.atomic.rmw.cmpxchg acqrel $mutex $state (global.get $mutex) (i32.const 0) (i32.const 2)))
        (br $again))))
    (func $unlock (type $plain)
      (if (i32.ne (struct.atomic.rmw.xchg acqrel $mutex $state (global.get $mutex) (i32.const 0)) (i32.const 1))
        (then (drop (waitqueue.notify (struct.get $mutex $queue (global.get $mutex)) (i32.const 1))))))

    ;; Counts without atomic instructions, and for the thread itself.
    (func (export "count") (type $run)
      (loop $l
        (call $lock)
        (global.set $count (i64.add (global.get $count) (i64.const 1)))
        (global.set $mine (i64.add (global.get $mine) (i64.const 1)))
        (call $unlock)
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.wrap_i64 (global.get $mine)))
    (func (export "counted") (result i64) (global.get $count))
    (func (export "summed") (result i64) (global.get $sum))

    ;; Threads with an even number give messages, and the others take them.
    (func $give (type $give)
      (block $done (loop $again
        (br_if $done (ref.is_null (global.atomic.rmw.cmpxchg seqcst $slot (ref.null $message) (local.get 0))))
        (call $wait-empty) (br $again)))
      (drop (waitqueue.notify (global.get $full) (i32.const -1))))
    ;; The slot has a message now, so wait until it is another one.
    (func $wait-empty (type $plain) (local $seen (ref null $message))
      (if (i32.eqz (ref.is_null (local.tee $seen (global.atomic.get seqcst $slot))))
        (then (drop (global.wait $slot (global.get $empty) (local.get $seen) (i64.const -1))))))
    (func $take (type $take) (local $message (ref null $message))
      (loop $again
        (if (ref.is_null (local.tee $message (global.atomic.rmw.xchg seqcst $slot (ref.null $message))))
          (then (drop (global.wait $slot (global.get $full) (ref.null (shared none)) (i64.const -1))) (br $again))))
      (drop (waitqueue.notify (global.get $empty) (i32.const -1)))
      (ref.as_non_null (local.get $message)))
    (func (export "exchange") (type $run)
      (loop $l
        (if (i32.and (local.get 0) (i32.const 1))
          (then
            (global.set $kept (call $take))
            (drop (global.atomic.rmw.add seqcst $sum (i64.extend_i32_u (struct.get $message $number (global.get $kept))))))
          (else (call $give (struct.new $message (local.get 1)))))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))

    ;; Waits again and again, so that timeouts, notifications and changes meet.
    (func (export "race") (type $run) (local $outcome i32)
      (loop $l
        (if (i32.and (local.get 0) (i32.const 1))
          (then
            (drop (global.atomic.rmw.add seqcst $count (i64.const 1)))
            (drop (waitqueue.notify (global.get $full) (i32.const 1))))
          (else
            (local.set $outcome (global.wait $count (global.get $full) (global.get $count) (i64.const 1000)))
            (if (i32.gt_u (local.get $outcome) (i32.const 2)) (then (return (i32.const 1))))))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))

    (func (export "forever") (type $run)
      (loop $l (drop (global.wait $stop (global.get $full) (i32.const 0) (i64.const -1))) (br_if $l (i32.eqz (global.get $stop))))
      (i32.const 5))
    (func (export "stop") (global.set $stop (i32.const 1)) (drop (waitqueue.notify (global.get $full) (i32.const -1)))))
  WAT

private def stressed(tier = Awsm::JIT::Tier::Automatic, store = R::Store.new) : R::ModuleInstance
  R::ModuleInstance.new(store, R::CompiledModule.new(Awsm::Text::Parser.parse(SOURCE), tier, shared_everything: true))
end

# Calls an export on *fibers* fibers of several threads at once, which each pass their
# number and *rounds*. The channel gets the results, or what was raised.
private def start(instance, name, rounds, fibers = THREADS) : Channel(Int32 | Exception)
  results = Channel(Int32 | Exception).new(fibers)
  context = Fiber::ExecutionContext::Parallel.new("waiting", THREADS)
  function = instance.exports[name].as(R::Function)
  fibers.times do |id|
    context.spawn do
      results.send(function.call([V.i32(id), V.i32(rounds)])[0].as_i32)
    rescue error
      results.send(error)
    end
  end
  results
end

private def finish(results, fibers = THREADS) : Array(Int32 | Exception)
  Array.new(fibers) { results.receive }
end

# All fibers have ended or are about to.
private def nothing_left(store) : Nil
  store.wait_queues.empty?.should be_true
  until store.thread_locals.size == 0
    Fiber.yield
  end
end

describe "Threads that wait for each other" do
  TIERS.each do |tier|
    describe "with #{tier} code" do
      it "have a mutex" do
        instance = stressed(tier)
        finish(start(instance, "count", 10_000)).should eq [10_000] * THREADS
        # More fibers than threads.
        finish(start(instance, "count", 1000, 40), 40).should eq [1000] * 40
        instance.call("counted").should eq [V.i64(10_000 * THREADS + 40_000)]
        nothing_left(instance.store)
      end

      it "exchange objects that the collector keeps" do
        instance = stressed(tier)
        results = start(instance, "exchange", 2000, 8)
        3.times { GC.collect; Fiber.yield }
        finish(results, 8).should eq [0] * 8
        instance.call("summed").should eq [V.i64(4_i64 * 2000 * 2001 // 2)]
        nothing_left(instance.store)
      end

      it "are notified while their time runs out" do
        instance = stressed(tier)
        finish(start(instance, "race", 3000, 8), 8).should eq [0] * 8
        instance.call("counted").should eq [V.i64(4 * 3000)]
        nothing_left(instance.store)
      end
    end
  end

  it "are all woken up, and leave the threads to others before" do
    instance = stressed
    # Far more than there are threads to wait.
    results = start(instance, "forever", 0, 200)
    until instance.store.wait_queues.size == 200
      Fiber.yield
    end
    finish(start(instance, "count", 100)).should eq [100] * THREADS
    instance.call("stop")
    finish(results, 200).should eq [5] * 200
    nothing_left(instance.store)
  end

  it "are all interrupted, whether they wait or are about to" do
    20.times do
      store = R::Store.new
      results = start(stressed(store: store), "forever", 0, 20)
      Fiber.yield
      store.interrupt
      finish(results, 20).each(&.should(be_a(R::Interrupted)))
      nothing_left(store)
    end
  end
end
