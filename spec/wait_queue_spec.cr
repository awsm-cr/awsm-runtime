require "./spec_helper"

private SOURCE = <<-WAT
  (module
    (type $s (shared (struct (field $a (mut i32)) (field $b (mut i64)) (field $r (mut (ref null (shared eq)))))))
    (type $a (shared (array (mut i32))))
    (type $l (shared (array (mut i64))))
    (type $u (struct (field $a (mut i32))))
    (type $v (array (mut i32)))
    (global $q (shared (ref (shared waitqueue))) (waitqueue.new))
    (global $s (shared (ref $s)) (struct.new_default $s))
    (global $a (shared (ref $a)) (array.new_default $a (i32.const 4)))
    (global $l (shared (ref $l)) (array.new_default $l (i32.const 4)))
    (global $i (shared mut i32) (i32.const 0))
    (global $j (shared mut i64) (i64.const 0))
    (global $local (thread_local mut i32) (i32.const 0))
    (global $mine (mut i32) (i32.const 0))
    (table $t shared 4 (ref null (shared eq)))
    (table $x shared i64 4 (ref null (shared eq)))
    (table $w 4 eqref)
    (memory $m 1 1 shared)
    (memory $n i64 1 1 shared)
    (memory $o 1)

    ;; What each finds is not zero if the parameter is not. It waits for a parameter of nanoseconds.
    (func (export "struct i32") (param i32 i64) (result i32)
      (struct.wait $s $a (global.get $s) (global.get $q) (local.get 0) (local.get 1)))
    (func (export "struct i64") (param i32 i64) (result i32)
      (struct.wait $s $b (global.get $s) (global.get $q) (i64.shl (i64.extend_i32_u (local.get 0)) (i64.const 40)) (local.get 1)))
    (func (export "struct ref") (param i32 i64) (result i32)
      (struct.wait $s $r (global.get $s) (global.get $q)
        (select (result (ref null (shared eq))) (ref.i31_shared (i32.const 1)) (ref.null (shared none)) (local.get 0)) (local.get 1)))
    (func (export "array i32") (param i32 i64) (result i32)
      (array.wait $a (global.get $a) (global.get $q) (i32.const 3) (local.get 0) (local.get 1)))
    (func (export "array i64") (param i32 i64) (result i32)
      (array.wait $l (global.get $l) (global.get $q) (i32.const 3) (i64.extend_i32_u (local.get 0)) (local.get 1)))
    (func (export "global i32") (param i32 i64) (result i32)
      (global.wait $i (global.get $q) (local.get 0) (local.get 1)))
    (func (export "global i64") (param i32 i64) (result i32)
      (global.wait $j (global.get $q) (i64.extend_i32_u (local.get 0)) (local.get 1)))
    (func (export "table i32") (param i32 i64) (result i32)
      (table.wait $t (global.get $q) (i32.const 3)
        (select (result (ref null (shared eq))) (global.get $s) (ref.null (shared none)) (local.get 0)) (local.get 1)))
    (func (export "table i64") (param i32 i64) (result i32)
      (table.wait $x (global.get $q) (i64.const 3)
        (select (result (ref null (shared eq))) (global.get $s) (ref.null (shared none)) (local.get 0)) (local.get 1)))
    (func (export "memory i32") (param i32 i64) (result i32)
      (memory.wait32 $m (global.get $q) (i32.const 65532) (local.get 0) (local.get 1)))
    (func (export "memory i64") (param i32 i64) (result i32)
      (memory.wait64 $n (global.get $q) (i64.const 65528) (i64.extend_i32_u (local.get 0)) (local.get 1)))

    (func (export "notify") (param i32) (result i32) (waitqueue.notify (global.get $q) (local.get 0)))
    (func (export "set") (param i32) (global.set $i (local.get 0)))
    (func (export "forever") (drop (global.wait $i (global.get $q) (i32.const 0) (i64.const -1))))

    (func (export "null struct") (drop (struct.wait $s $a (ref.null $s) (global.get $q) (i32.const 1) (i64.const 0))))
    (func (export "null array") (drop (array.wait $a (ref.null $a) (global.get $q) (i32.const 0) (i32.const 1) (i64.const 0))))
    (func (export "null queue") (drop (global.wait $i (ref.null (shared waitqueue)) (i32.const 1) (i64.const 0))))
    (func (export "notify null") (drop (waitqueue.notify (ref.null (shared nowaitqueue)) (i32.const 1))))
    (func (export "element") (drop (array.wait $a (global.get $a) (global.get $q) (i32.const 4) (i32.const 1) (i64.const 0))))
    (func (export "table element") (drop (table.wait $t (global.get $q) (i32.const 4) (ref.null (shared none)) (i64.const 0))))
    (func (export "unaligned32") (drop (memory.wait32 $m (global.get $q) (i32.const 65534) (i32.const 1) (i64.const 0))))
    (func (export "unaligned64") (drop (memory.wait64 $m (global.get $q) (i32.const 4) (i64.const 1) (i64.const 0))))
    (func (export "outside") (drop (memory.wait32 $m (global.get $q) (i32.const 65536) (i32.const 1) (i64.const 0))))
    (func (export "far outside") (drop (memory.wait64 $n (global.get $q) (i64.const -8) (i64.const 1) (i64.const 0))))
    (func (export "unshared struct") (drop (struct.wait $u $a (struct.new_default $u) (global.get $q) (i32.const 1) (i64.const 0))))
    (func (export "unshared array") (drop (array.wait $v (array.new_default $v (i32.const 1)) (global.get $q) (i32.const 0) (i32.const 1) (i64.const 0))))
    (func (export "unshared global") (drop (global.wait $mine (global.get $q) (i32.const 1) (i64.const 0))))
    (func (export "thread-local global") (drop (global.wait $local (global.get $q) (i32.const 1) (i64.const 0))))
    (func (export "unshared table") (drop (table.wait $w (global.get $q) (i32.const 0) (ref.i31 (i32.const 1)) (i64.const 0))))
    (func (export "unshared memory") (drop (memory.wait32 $o (global.get $q) (i32.const 0) (i32.const 1) (i64.const 0)))))
  WAT

private PLACES = ["struct i32", "struct i64", "struct ref", "array i32", "array i64", "global i32", "global i64", "table i32",
                  "table i64", "memory i32", "memory i64"]

private NOTIFIED  = [V.i32(0)]
private NOT_EQUAL = [V.i32(1)]
private TIMED_OUT = [V.i32(2)]
private FOREVER   = V.i64(-1)

private def with_queues(source = SOURCE, tier = Awsm::JIT::Tier::Automatic, store = R::Store.new, limits = R::ExecutionLimits.default) : R::ModuleInstance
  R::ModuleInstance.new(store, R::CompiledModule.new(Awsm::Text::Parser.parse(source), tier, shared_everything: true), limits: limits)
end

# Calls a function on another fiber. The channel gets what it returns or raises.
private def start(instance, name, args = [] of V) : Channel(Array(V) | Exception)
  Channel(Array(V) | Exception).new(1).tap do |channel|
    spawn do
      channel.send(instance.call(name, args))
    rescue error
      channel.send(error)
    end
  end
end

# Notifies until *count* fibers woke up, which need time to begin to wait.
private def notify(instance, count = 1) : Nil
  while count > 0
    count -= instance.call("notify", [V.i32(count)])[0].as_i32
    Fiber.yield
  end
end

describe "Wait queues" do
  TIERS.each do |tier|
    describe "with #{tier} code" do
      it "wait for every kind of place" do
        instance = with_queues(tier: tier)
        PLACES.each do |place|
          instance.call(place, [V.i32(1), FOREVER]).should eq NOT_EQUAL
          instance.call(place, [V.i32(0), V.i64(0)]).should eq TIMED_OUT
          instance.call(place, [V.i32(0), V.i64(1000)]).should eq TIMED_OUT
          waiting = start(instance, place, [V.i32(0), FOREVER])
          notify(instance)
          waiting.receive.should eq NOTIFIED
        end
        instance.call("notify", [V.i32(-1)]).should eq [V.i32(0)]
        instance.store.wait_queues.empty?.should be_true
      end

      it "trap like other accesses, and where nobody could ever notify" do
        instance = with_queues(tier: tier)
        {
          "null struct" => "null structure reference", "null array" => "null array reference",
          "null queue" => "null reference", "notify null" => "null reference",
          "element" => "out of bounds array access", "table element" => "out of bounds table access",
          "unaligned32" => "unaligned atomic", "unaligned64" => "unaligned atomic",
          "outside" => "out of bounds memory access", "far outside" => "out of bounds memory access",
          "unshared struct" => "expected shared struct", "unshared array" => "expected shared array",
          "unshared global" => "expected shared global", "thread-local global" => "expected shared global",
          "unshared table" => "expected shared table", "unshared memory" => "expected shared memory",
        }.each { |name, message| expect_trap(message) { instance.call(name) } }
      end
    end
  end

  it "wake those first that have waited the longest" do
    instance = with_queues
    order = Channel(Int32).new(5)
    5.times do |i|
      spawn do
        instance.call(PLACES[i], [V.i32(0), FOREVER])
        order.send(i)
      end
      # Wait until it does.
      until instance.store.wait_queues.size == i + 1
        Fiber.yield
      end
    end
    instance.call("notify", [V.i32(0)]).should eq [V.i32(0)]
    # They run in any order if they wake up together.
    2.times do |i|
      instance.call("notify", [V.i32(1)]).should eq [V.i32(1)]
      order.receive.should eq i
    end
    instance.call("notify", [V.i32(2)]).should eq [V.i32(2)]
    Set{order.receive, order.receive}.should eq Set{2, 3}
    instance.call("notify", [V.i32(-1)]).should eq [V.i32(1)]
    order.receive.should eq 4
  end

  it "let the fiber that waits be interrupted" do
    store = R::Store.new
    instance = with_queues(store: store)
    waiting = Array.new(3) { start(instance, "forever") }
    until store.wait_queues.size == 3
      Fiber.yield
    end
    store.interrupt
    waiting.each(&.receive.should(be_a(R::Interrupted)))
    store.wait_queues.empty?.should be_true
  end

  it "count waiting as work" do
    instance = with_queues(limits: R::ExecutionLimits.new(max_instructions: 1_000_000_u64))
    expect_raises(R::GasExhausted) { instance.call("forever") }
    instance.call("global i32", [V.i32(0), V.i64(1000)]).should eq TIMED_OUT
    instance.store.wait_queues.empty?.should be_true
  end

  it "are values that the host can keep and pass on" do
    source = <<-WAT
      (module
        (func (export "new") (result (ref (shared waitqueue))) (waitqueue.new))
        (func (export "null") (result (ref null (shared waitqueue))) (ref.null (shared nowaitqueue)))
        (func (export "same") (param (ref null (shared waitqueue))) (result (ref null (shared waitqueue))) (local.get 0))
        (func (export "never") (param (ref null waitqueue)))
        (func (export "notify") (param (ref (shared waitqueue))) (result i32) (waitqueue.notify (local.get 0) (i32.const 1)))
        (func (export "test") (param (ref null (shared waitqueue))) (result i32 i32)
          (ref.test (ref (shared waitqueue)) (local.get 0))
          (ref.test (ref null (shared nowaitqueue)) (local.get 0))))
      WAT
    instance = with_queues(source)
    queue = instance.call("new")[0]
    queue.kind.should eq V::Kind::WaitQueueRef
    queue.to_s.should start_with "waitqueueref(0x"
    instance.call("same", [queue]).should eq [queue]
    instance.call("notify", [queue]).should eq [V.i32(0)]
    instance.call("test", [queue]).should eq [V.i32(1), V.i32(0)]
    null = instance.call("null")[0]
    null.should eq V.null(V::Kind::WaitQueueRef)
    instance.call("test", [null]).should eq [V.i32(0), V.i32(1)]
    instance.call("never", [null]).should be_empty
    expect_raises(Awsm::Error::TypeMismatch) { instance.call("never", [queue]) }
    expect_raises(Awsm::Error::TypeMismatch) { instance.call("notify", [null]) }
    expect_raises(Awsm::Error::TypeMismatch) { instance.call("same", [V.null(V::Kind::AnyRef)]) }
    expect_raises(Awsm::Error::RuntimeError, "another store") { with_queues(source).call("same", [queue]) }
  end

  it "take memory only as long as something refers to them" do
    source = <<-WAT
      (module
        (type $a (shared (array (mut (ref null (shared waitqueue))))))
        (global $a (shared (ref $a)) (array.new_default $a (i32.const 100000)))
        (func (export "make") (param $n i32) (param $keep i32) (local $i i32)
          (loop $l
            (array.set $a (global.get $a) (i32.mul (local.get $i) (local.get $keep)) (publish (waitqueue.new)))
            (br_if $l (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))))
      WAT
    instance = with_queues(source, limits: R::ExecutionLimits.new(max_object_memory: 1_u64 << 20))
    instance.call("make", [V.i32(300_000), V.i32(0)])
    expect_trap("out of garbage collected memory") { instance.call("make", [V.i32(100_000), V.i32(1)]) }
  end
end
