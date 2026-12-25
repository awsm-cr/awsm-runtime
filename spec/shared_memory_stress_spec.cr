require "./spec_helper"

# Synchronization as compilers build it from atomic instructions. Everything
# protected by it uses plain loads and stores, which lose updates, or see old
# ones, as soon as anything below is not atomic, not ordered or not woken.
private SYNCHRONIZED = <<-WAT
  (module
    (import "env" "memory" (memory 1 64 shared))

    ;; A mutex is 0 if free, 1 if locked, and 2 if others may be waiting for it.
    (func $lock (param $at i32) (local $state i32)
      (if (local.tee $state (i32.atomic.rmw.cmpxchg (local.get $at) (i32.const 0) (i32.const 1)))
        (then
          (if (i32.ne (local.get $state) (i32.const 2))
            (then (local.set $state (i32.atomic.rmw.xchg (local.get $at) (i32.const 2)))))
          (block $locked
            (loop $again
              (br_if $locked (i32.eqz (local.get $state)))
              (drop (memory.atomic.wait32 (local.get $at) (i32.const 2) (i64.const -1)))
              (local.set $state (i32.atomic.rmw.xchg (local.get $at) (i32.const 2)))
              (br $again))))))
    (func $unlock (param $at i32)
      (if (i32.ne (i32.atomic.rmw.sub (local.get $at) (i32.const 1)) (i32.const 1))
        (then
          (i32.atomic.store (local.get $at) (i32.const 0))
          (drop (memory.atomic.notify (local.get $at) (i32.const 1))))))

    ;; A semaphore is the number of permits.
    (func $acquire (param $at i32) (local $permits i32)
      (loop $again
        (if (i32.eqz (local.tee $permits (i32.atomic.load (local.get $at))))
          (then
            (drop (memory.atomic.wait32 (local.get $at) (i32.const 0) (i64.const -1)))
            (br $again)))
        (br_if $again (i32.ne (local.get $permits)
          (i32.atomic.rmw.cmpxchg (local.get $at) (local.get $permits) (i32.sub (local.get $permits) (i32.const 1)))))))
    (func $release (param $at i32)
      (drop (i32.atomic.rmw.add (local.get $at) (i32.const 1)))
      (drop (memory.atomic.notify (local.get $at) (i32.const 1))))

    ;; Counts in every width, with neighbours that others change, and with a
    ;; loop around an exchange of 16 bits.
    (func (export "count") (param $rounds i32) (local $old i32)
      (loop $next
        (drop (i32.atomic.rmw.add (i32.const 0) (i32.const 1)))
        (drop (i64.atomic.rmw.sub (i32.const 8) (i64.const 1)))
        (drop (i32.atomic.rmw8.add_u (i32.const 16) (i32.const 1)))
        (drop (i32.atomic.rmw8.sub_u (i32.const 17) (i32.const 1)))
        (drop (i32.atomic.rmw16.add_u (i32.const 18) (i32.const 3)))
        (drop (i64.atomic.rmw32.xor_u (i32.const 20) (i64.const 0x55)))
        (loop $again
          (local.set $old (i32.atomic.load16_u (i32.const 24)))
          (br_if $again (i32.ne (local.get $old)
            (i32.atomic.rmw16.cmpxchg_u (i32.const 24) (local.get $old) (i32.add (local.get $old) (i32.const 1))))))
        (br_if $next (local.tee $rounds (i32.sub (local.get $rounds) (i32.const 1))))))

    ;; Counts without atomic instructions, protected by the mutex.
    (func (export "locked") (param $rounds i32)
      (loop $next
        (call $lock (i32.const 64))
        (i64.store (i32.const 128) (i64.add (i64.load (i32.const 128)) (i64.const 1)))
        (call $unlock (i32.const 64))
        (br_if $next (local.tee $rounds (i32.sub (local.get $rounds) (i32.const 1))))))

    ;; A ring buffer of 8 numbers at 256. Free slots are counted at 192, numbers
    ;; at 196. The mutex at 200 protects where to write, at 204, and to read, at 208.
    (func (export "open") (i32.atomic.store (i32.const 192) (i32.const 8)))
    (func (export "produce") (param $count i32)
      (loop $next
        (call $acquire (i32.const 192))
        (call $lock (i32.const 200))
        (i32.store offset=256 (i32.shl (i32.and (i32.load (i32.const 204)) (i32.const 7)) (i32.const 2)) (local.get $count))
        (i32.store (i32.const 204) (i32.add (i32.load (i32.const 204)) (i32.const 1)))
        (call $unlock (i32.const 200))
        (call $release (i32.const 196))
        (br_if $next (local.tee $count (i32.sub (local.get $count) (i32.const 1))))))
    (func (export "consume") (param $count i32) (result i64) (local $sum i64)
      (loop $next
        (call $acquire (i32.const 196))
        (call $lock (i32.const 200))
        (local.set $sum (i64.add (local.get $sum) (i64.extend_i32_u
          (i32.load offset=256 (i32.shl (i32.and (i32.load (i32.const 208)) (i32.const 7)) (i32.const 2))))))
        (i32.store (i32.const 208) (i32.add (i32.load (i32.const 208)) (i32.const 1)))
        (call $unlock (i32.const 200))
        (call $release (i32.const 192))
        (br_if $next (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))
      (local.get $sum))

    ;; Takes turns with another fiber: each waits until the number at 576 is $me.
    (func (export "alternate") (param $me i32) (param $rounds i32)
      (loop $next
        (block $mine
          (loop $again
            (br_if $mine (i32.eq (i32.atomic.load (i32.const 576)) (local.get $me)))
            (drop (memory.atomic.wait32 (i32.const 576) (i32.xor (local.get $me) (i32.const 1)) (i64.const -1)))
            (br $again)))
        (i32.store (i32.const 640) (i32.add (i32.load (i32.const 640)) (i32.const 1)))
        (i32.atomic.store (i32.const 576) (i32.xor (local.get $me) (i32.const 1)))
        (drop (memory.atomic.notify (i32.const 576) (i32.const 1)))
        (br_if $next (local.tee $rounds (i32.sub (local.get $rounds) (i32.const 1))))))

    ;; Litmus test "message passing". Whoever sees a number at 768 must also see
    ;; what was written before it, with a plain store, at 1024.
    (func (export "send") (param $last i32) (local $number i32)
      (loop $next
        (local.set $number (i32.add (local.get $number) (i32.const 1)))
        (i32.store (i32.const 1024) (local.get $number))
        (i32.atomic.store (i32.const 768) (local.get $number))
        (br_if $next (i32.lt_u (local.get $number) (local.get $last)))))
    (func (export "receive") (param $last i32) (result i32) (local $number i32) (local $wrong i32)
      (loop $next
        (local.set $number (i32.atomic.load (i32.const 768)))
        (local.set $wrong (i32.add (local.get $wrong) (i32.lt_u (i32.load (i32.const 1024)) (local.get $number))))
        (br_if $next (i32.lt_u (local.get $number) (local.get $last))))
      (local.get $wrong))

    ;; Litmus test "store buffering". In every round, each of two fibers writes
    ;; the round to a place of its own and then reads that of the other. Not both
    ;; may miss what the other wrote. Notes at $notes the rounds that missed it.
    (func (export "buffer") (param $mine i32) (param $other i32) (param $notes i32) (param $rounds i32) (local $round i32)
      (loop $next
        (local.set $round (i32.add (local.get $round) (i32.const 1)))
        ;; Starts the round together with the other fiber.
        (i32.atomic.store offset=128 (local.get $mine) (local.get $round))
        (loop $early
          (br_if $early (i32.lt_u (i32.atomic.load offset=128 (local.get $other)) (local.get $round))))
        (i32.atomic.store (local.get $mine) (local.get $round))
        (i32.store8 (i32.add (local.get $notes) (local.get $round))
          (i32.lt_u (i32.atomic.load (local.get $other)) (local.get $round)))
        (br_if $next (i32.lt_u (local.get $round) (local.get $rounds)))))

    ;; Grows, writes the address of the last word to itself, and publishes it.
    (func (export "grow") (local $last i32)
      (loop $next
        (local.set $last (i32.sub (i32.mul (i32.add (memory.grow (i32.const 1)) (i32.const 1)) (i32.const 65536)) (i32.const 4)))
        (i32.store (local.get $last) (local.get $last))
        (i32.atomic.store (i32.const 512) (local.get $last))
        (br_if $next (i32.lt_u (memory.size) (i32.const 64)))))
    ;; Follows until everything has grown. Nothing published is out of bounds.
    (func (export "follow") (result i32) (local $last i32) (local $wrong i32)
      (loop $next
        (local.set $last (i32.atomic.load (i32.const 512)))
        (if (local.get $last)
          (then (local.set $wrong (i32.add (local.get $wrong) (i32.ne (i32.load (local.get $last)) (local.get $last))))))
        (br_if $next (i32.lt_u (local.get $last) (i32.const 0x3ffffc))))
      (local.get $wrong)))
  WAT

private SYSTEM_THREADS = 4
private FIBERS         = 8

# Longer than anything here takes. Interrupting makes a lost wake-up a failure.
private PATIENCE = 60.seconds

# Calls functions of instances in stores of their own at the same time, and
# returns their results.
private def run(memory : R::Memory, tier, calls : Array({String, Array(V)})) : Array(Array(V))
  compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(SYNCHRONIZED), tier)
  threads = Fiber::ExecutionContext::Parallel.new("stress", SYSTEM_THREADS)
  results = Channel({Int32, Array(V) | Exception}).new(calls.size)
  stores = calls.map_with_index do |(name, arguments), index|
    linker = R::Linker.new
    linker.define("env", "memory", memory)
    store = R::Store.new
    instance = R::ModuleInstance.new(store, compiled, linker)
    threads.spawn do
      results.send({index, instance.call(name, arguments)})
    rescue error
      results.send({index, error})
    end
    store
  end
  done = [] of {Int32, Array(V)}
  calls.size.times do
    select
    when result = results.receive
      index, outcome = result
      raise outcome if outcome.is_a?(Exception)
      done << {index, outcome}
    when timeout(PATIENCE)
      fail "still running: #{calls.map(&.first)}"
    end
  end
  done.sort_by(&.first).map(&.last)
ensure
  stores.try(&.each(&.interrupt))
end

private def stress_memory : R::Memory
  R::Memory.new(Awsm::Types::Limits.new(1, 64), shared: true)
end

describe "Shared memories on several threads" do
  TIERS.each do |tier|
    context "with #{tier} code" do
      it "loses no atomic update" do
        memory = stress_memory
        rounds = 300_000
        run(memory, tier, [{"count", [V.i32(rounds)]}] * FIBERS)
        total = rounds * FIBERS
        memory.read(Int32, 0).should eq total
        memory.read(Int64, 8).should eq -total
        memory.read(UInt8, 16).should eq total.to_u8!
        memory.read(UInt8, 17).should eq (-total).to_u8!
        memory.read(UInt16, 18).should eq (total * 3).to_u16!
        memory.read(UInt32, 20).should eq 0
        memory.read(UInt16, 24).should eq total.to_u16!
        memory.read(UInt16, 26).should eq 0
      end

      it "protects plain accesses with a mutex" do
        memory = stress_memory
        rounds = 1_000_000
        run(memory, tier, [{"locked", [V.i32(rounds)]}] * FIBERS)
        memory.read(Int64, 128).should eq rounds * FIBERS
        memory.read(Int32, 64).should eq 0
      end

      it "passes everything through a ring buffer once" do
        memory = stress_memory
        count = 30_000
        instantiate_and_open(memory, tier)
        calls = Array.new(FIBERS) { |index| {index.even? ? "produce" : "consume", [V.i32(count)]} }
        sums = run(memory, tier, calls).reject(&.empty?).sum(&.first.as_i64)
        sums.should eq (FIBERS // 2).to_i64 * count * (count + 1) // 2
        {memory.read(Int32, 192), memory.read(Int32, 196)}.should eq({8, 0})
      end

      it "takes turns by waiting and notifying" do
        memory = stress_memory
        rounds = 10_000
        run(memory, tier, [{"alternate", [V.i32(0), V.i32(rounds)]}, {"alternate", [V.i32(1), V.i32(rounds)]}])
        memory.read(Int32, 640).should eq rounds * 2
      end

      it "orders plain accesses by atomic ones" do
        memory = stress_memory
        last = [V.i32(3_000_000)]
        results = run(memory, tier, [{"send", last}] + [{"receive", last}] * 3)
        results.should eq [[] of V] + [[V.i32(0)]] * 3
      end

      it "has one order of all atomic accesses" do
        memory = R::Memory.new(Awsm::Types::Limits.new(64, 64), shared: true)
        rounds = 1_000_000
        first, second = 1 << 20, 2 << 20
        run(memory, tier, [
          {"buffer", [V.i32(4096), V.i32(8192), V.i32(first), V.i32(rounds)]},
          {"buffer", [V.i32(8192), V.i32(4096), V.i32(second), V.i32(rounds)]},
        ])
        notes = {first, second}.map { |at| Bytes.new(rounds).tap { |bytes| memory.read(at + 1, bytes) } }
        (0...rounds).count { |round| notes.all? { |missed| missed[round] == 1 } }.should eq 0
      end

      it "sees every page that another thread has added" do
        50.times do
          memory = stress_memory
          results = run(memory, tier, [{"follow", [] of V}] * (FIBERS - 1) + [{"grow", [] of V}])
          results.reject(&.empty?).should eq [[V.i32(0)]] * (FIBERS - 1)
          memory.size.should eq 64
        end
      end
    end
  end
end

private def instantiate_and_open(memory : R::Memory, tier) : Nil
  linker = R::Linker.new
  linker.define("env", "memory", memory)
  instantiate(SYNCHRONIZED, linker: linker, tier: tier).call("open")
end
