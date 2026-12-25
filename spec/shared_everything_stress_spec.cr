require "./spec_helper"

private alias T = Awsm::Types

private THREADS = 4

# Threads that all use the same objects of the same store at the same time.
private SOURCE = <<-WAT
  (module
    (type $run (shared (func (param i32 i32) (result i32))))
    (type $node (shared (struct (field $value i32) (field $next (ref null $node)))))
    (type $counters (shared (array (mut i32))))
    (type $box (shared (struct (field (mut i32)) (field (mut i64)) (field (mut i32)))))
    (type $back (shared (func)))
    (import "h" "back" (func $back (type $back)))
    (global $count (shared mut i64) (i64.const 0))
    (global $head (shared mut (ref null $node)) (ref.null $node))
    (global $counters (shared (ref $counters)) (array.new_default $counters (i32.const 8)))
    (global $box (shared (ref $box)) (struct.new_default $box))
    (global $vector (shared mut v128) (v128.const i64x2 0 0))
    (global $published (shared mut (ref null $box)) (ref.null $box))
    (table $functions shared 4 (ref null (shared func)))
    (table $grows (export "grows") shared 0 (ref null (shared any)))
    (table $slot shared 1 (ref null (shared eq)))
    (elem (table $functions) (i32.const 0) (shared (ref null (shared func))) (ref.func $increment) (ref.func $increment))

    ;; Every way to count: afterwards, all counters have the same value.
    (func $increment (type $run)
      (drop (global.atomic.rmw.add acqrel $count (i64.const 1)))
      (drop (array.atomic.rmw.add seqcst $counters (global.get $counters) (i32.const 3) (i32.const 1)))
      (drop (struct.atomic.rmw.sub acqrel $box 0 (global.get $box) (i32.const -1)))
      (drop (struct.atomic.rmw.add seqcst $box 1 (global.get $box) (i64.const 1)))
      (call $locked)
      (i32.const 0))
    ;; A spin lock around a counter that is not atomic.
    (type $plain (shared (func)))
    (func $locked (type $plain)
      (block $taken (loop $again
        (br_if $taken (i32.eqz (array.atomic.rmw.cmpxchg acqrel $counters (global.get $counters) (i32.const 0) (i32.const 0) (i32.const 1))))
        pause (br $again)))
      (struct.set $box 2 (global.get $box) (i32.add (struct.get $box 2 (global.get $box)) (i32.const 1)))
      (array.atomic.set acqrel $counters (global.get $counters) (i32.const 0) (i32.const 0)))
    (func (export "count") (type $run)
      (loop $l
        (drop (call_indirect $functions (type $run) (local.get 0) (local.get 1) (i32.and (local.get 1) (i32.const 1))))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))
    (func (export "counts") (result i64 i32 i32 i64 i32)
      (global.get $count) (array.get $counters (global.get $counters) (i32.const 3))
      (struct.get $box 0 (global.get $box)) (struct.get $box 1 (global.get $box)) (struct.get $box 2 (global.get $box)))

    ;; Pushes to a list without a lock, while others do, and allocates garbage.
    (func (export "push") (type $run) (local $old (ref null $node)) (local $new (ref null $node)) (local $seen (ref null $node))
      (loop $l
        (drop (array.new_default $counters (i32.const 100)))
        (local.set $old (global.atomic.get acqrel $head))
        (block $done (loop $again
          (local.set $new (struct.new $node (local.get 1) (local.get $old)))
          (local.set $seen (global.atomic.rmw.cmpxchg seqcst $head (local.get $old) (local.get $new)))
          (br_if $done (ref.eq (local.get $seen) (local.get $old)))
          (local.set $old (local.get $seen)) (br $again)))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))
    (func (export "sum") (result i64 i32) (local $node (ref null $node)) (local $sum i64) (local $size i32)
      (local.set $node (global.get $head))
      (block $end (loop $l
        (br_if $end (ref.is_null (local.get $node)))
        (local.set $sum (i64.add (local.get $sum) (i64.extend_i32_u (struct.get $node $value (local.get $node)))))
        (local.set $size (i32.add (local.get $size) (i32.const 1)))
        (local.set $node (struct.get $node $next (local.get $node))) (br $l)))
      (local.get $sum) (local.get $size))

    ;; Whoever finds an object finds its contents, even without any order.
    (func (export "publish") (type $run) (local $box (ref null $box)) (local $any (ref null (shared eq)))
      (loop $l
        (global.set $published (struct.new $box (local.get 1) (i64.extend_i32_u (local.get 1)) (local.get 1)))
        (local.set $box (global.get $published))
        (if (i32.eqz (struct.get $box 0 (local.get $box))) (then (return (i32.const 1))))
        (if (i32.ne (struct.get $box 0 (local.get $box)) (i32.wrap_i64 (struct.get $box 1 (local.get $box)))) (then (return (i32.const 2))))
        (table.set $slot (i32.const 0) (array.new $counters (local.get 1) (i32.const 3)))
        (local.set $any (table.get $slot (i32.const 0)))
        (if (i32.ne (array.get $counters (ref.cast (ref $counters) (local.get $any)) (i32.const 0))
                    (array.get $counters (ref.cast (ref $counters) (local.get $any)) (i32.const 2))) (then (return (i32.const 3))))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))

    ;; Both halves of a vector always come from the same write.
    (func (export "vectors") (type $run) (local $v v128)
      (loop $l
        (global.set $vector (i64x2.splat (i64.extend_i32_u (i32.add (local.get 0) (local.get 1)))))
        (local.set $v (global.get $vector))
        (if (i64.ne (i64x2.extract_lane 0 (local.get $v)) (i64x2.extract_lane 1 (local.get $v))) (then (return (i32.const 1))))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))

    ;; Grows a table by elements that are never null.
    (func (export "grow") (type $run) (local $size i32)
      (loop $l
        (if (i32.eq (table.grow $grows (ref.i31_shared (local.get 1)) (i32.const 3)) (i32.const -1)) (then (return (i32.const 1))))
        (local.set $size (table.size $grows))
        (if (ref.is_null (table.get $grows (i32.sub (local.get $size) (i32.const 1)))) (then (return (i32.const 2))))
        (br_if $l (local.tee 1 (i32.sub (local.get 1) (i32.const 1)))))
      (i32.const 0))

    (func (export "meet") (type $run) (call $back) (i32.const 0))
    (func (export "spin") (type $run) (loop $l (br $l)) (unreachable)))
  WAT

private def shared_everything(tier, store = R::Store.new, limits = R::ExecutionLimits.default, &back : ->) : R::ModuleInstance
  linker = R::Linker.new
  linker.define_host_function("h", "back", NOTHING, shared: true) { back.call; [] of V }
  R::ModuleInstance.new(store, R::CompiledModule.new(Awsm::Text::Parser.parse(SOURCE), tier, shared_everything: true), linker, limits)
end

# Calls an export on several threads at once, which each pass their number and
# *rounds*. Returns the results, or what was raised.
private def on_threads(instance, name, rounds) : Array(Int32 | Exception)
  results = Channel(Int32 | Exception).new(THREADS)
  context = Fiber::ExecutionContext::Parallel.new("shared", THREADS)
  function = instance.exports[name].as(R::Function)
  THREADS.times do |id|
    context.spawn do
      results.send(function.call([V.i32(id), V.i32(rounds)])[0].as_i32)
    rescue error
      results.send(error)
    end
  end
  Array.new(THREADS) { results.receive }
end

describe "Threads that share everything" do
  TIERS.each do |tier|
    describe "with #{tier} code" do
      it "count together" do
        instance = shared_everything(tier) { }
        on_threads(instance, "count", 30_000).should eq [0] * THREADS
        total = 30_000 * THREADS
        instance.call("counts").map(&.low_bits).should eq [total] * 5
      end

      it "build a list together that the collector keeps" do
        instance = shared_everything(tier) { }
        3.times { on_threads(instance, "push", 3000).should eq [0] * THREADS; GC.collect }
        instance.call("sum").map(&.low_bits).should eq [3 * THREADS * 3000_u64 * 3001 // 2, 3 * THREADS * 3000]
      end

      it "see only complete objects, vectors and tables" do
        instance = shared_everything(tier) { }
        on_threads(instance, "publish", 30_000).should eq [0] * THREADS
        on_threads(instance, "vectors", 30_000).should eq [0] * THREADS
        on_threads(instance, "grow", 5000).should eq [0] * THREADS
        instance.exports["grows"].as(R::Table).size.should eq 3 * 5000 * THREADS
      end
    end
  end

  it "run in the same store at the same time" do
    arrived = Atomic(Int32).new(0)
    all = Channel(Nil).new
    # Nobody returns before everyone is here.
    instance = shared_everything(Awsm::JIT::Tier::Automatic) do
      arrived.add(1) == THREADS - 1 ? all.close : all.receive?
    end
    on_threads(instance, "meet", 1).should eq [0] * THREADS
  end

  it "are all interrupted, and do not keep others out of the store" do
    store = R::Store.new
    instance = shared_everything(Awsm::JIT::Tier::Automatic, store) { }
    done = Channel(Array(Int32 | Exception)).new(1)
    spawn { done.send(on_threads(instance, "spin", 1)) }
    # Functions that are not shared still run.
    instance.call("sum").map(&.low_bits).should eq [0, 0]
    store.interrupt
    done.receive.each(&.should(be_a(R::Interrupted)))
  end

  it "each have the limits of the instance" do
    instance = shared_everything(Awsm::JIT::Tier::Automatic, limits: R::ExecutionLimits.new(max_instructions: 100_000_u64)) { }
    on_threads(instance, "spin", 1).each(&.should(be_a(R::GasExhausted)))
  end

  it "allocate for one memory budget, which counts what is dropped only until it is needed" do
    budget = R::MemoryBudget.new(6_u64 << 20)
    instance = shared_everything(Awsm::JIT::Tier::Automatic, R::Store.new(budget)) { }
    # Drops 16 MB.
    on_threads(instance, "push", 10_000).should eq [0] * THREADS
    instance.call("sum").last.should eq V.i32(THREADS * 10_000)
    budget.used.should be <= budget.maximum
    # The list alone gets too long.
    errors = on_threads(instance, "push", 100_000).select(Exception)
    errors.should_not be_empty
    errors.each(&.message.to_s.should(contain("out of garbage collected memory")))
    budget.used.should be <= budget.maximum
  end
end
