require "./spec_helper"

private alias T = Awsm::Types

private SHARED_EQ = T::ValueType.ref(T::AbstractHeapType::Eq, sharedness: :shared)

private def with_locals(source : String, tier = Awsm::JIT::Tier::Automatic, store = R::Store.new, linker = R::Linker.new, limits = R::ExecutionLimits.default) : R::ModuleInstance
  R::ModuleInstance.new(store, R::CompiledModule.new(Awsm::Text::Parser.parse("(module #{source})"), tier, shared_everything: true), linker, limits)
end

# What the block returns on a fiber that ends before this does.
private def elsewhere(&block : -> T) : T forall T
  results = Channel(T | Exception).new
  fiber = spawn do
    results.send(block.call)
  rescue error
    results.send(error)
  end
  result = results.receive
  until fiber.dead?
    Fiber.yield
  end
  result.is_a?(Exception) ? raise result : result.as(T)
end

# A type and two values of it.
private VALUES = {
  "i32"                     => [V.i32(1), V.i32(-1)],
  "i64"                     => [V.i64(1), V.i64(Int64::MIN)],
  "f32"                     => [V.f32(1.5_f32), V.f32(-0.0_f32)],
  "f64"                     => [V.f64(1.5), V.f64(-0.0)],
  "v128"                    => [V.bits(V::Kind::V128, 1_u64, 2_u64), V.bits(V::Kind::V128, UInt64::MAX, 7_u64)],
  "(ref null (shared eq))"  => [V.i31_ref(5), V.i31_ref(-5)],
  "(ref null (shared i31))" => [V.i31_ref(5), V.i31_ref(-5)],
}

private COUNTER = <<-WAT
  (global $c (export "c") (thread_local mut i32) (i32.const 0))
  (func (export "add") (param i32) (result i32) (global.set $c (i32.add (global.get $c) (local.get 0))) (global.get $c))
  WAT

describe "Thread-local globals" do
  TIERS.each do |tier|
    describe "with #{tier} code" do
      VALUES.each do |type, values|
        it "of type #{type} differ between fibers" do
          instance = with_locals(<<-WAT, tier)
            (global $before (thread_local mut i32) (i32.const 0))
            (global $g (export "g") (thread_local mut #{type}) (#{type.starts_with?('(') ? "ref.null (shared none)" : type == "v128" ? "v128.const i64x2 0 0" : "#{type}.const 0"}))
            (global $after (thread_local mut i64) (i64.const 0))
            (func (export "get") (result #{type}) (global.get $g))
            (func (export "set") (param #{type}) (global.set $before (i32.const -1)) (global.set $after (i64.const -1)) (global.set $g (local.get 0)))
            WAT
          global = instance.exports["g"].as(R::Global)
          zero = instance.call("get")
          global.value.should eq zero[0]
          values.each do |value|
            instance.call("set", [value])
            elsewhere do
              global.value.should eq zero[0]
              instance.call("get").should eq zero
              instance.call("set", [values[0]])
              instance.call("get").should eq [values[0]]
              global.value = values[1]
              instance.call("get").should eq [values[1]]
            end
            instance.call("get").should eq [value]
            global.value.should eq value
          end
          instance.store.thread_locals.size.should eq 1
        end
      end

      it "can be accessed atomically, though nobody else sees them" do
        instance = with_locals(<<-WAT, tier)
          (type $n (shared (struct)))
          (global $i (thread_local mut i32) (i32.const 0))
          (global $j (thread_local mut i64) (i64.const 0))
          (global $r (thread_local mut (ref null (shared eq))) (ref.null (shared none)))
          (func (export "test") (result i32 i32 i64 i64 i32 i32)
            (global.atomic.rmw.add seqcst $i (i32.const 3))
            (global.atomic.rmw.xchg acqrel $i (i32.const 7))
            (global.atomic.set seqcst $j (i64.const 9))
            (global.atomic.rmw.cmpxchg seqcst $j (i64.const 9) (i64.const 11))
            (global.atomic.get acqrel $j)
            (ref.is_null (global.atomic.rmw.cmpxchg seqcst $r (ref.null (shared none)) (struct.new $n)))
            (ref.is_null (global.atomic.get seqcst $r)))
          WAT
        expected = [V.i32(0), V.i32(3), V.i64(9), V.i64(11), V.i32(1), V.i32(0)]
        elsewhere { instance.call("test") }.should eq expected
        instance.call("test").should eq expected
      end

      it "keep the values of a fiber while others run, and in calls of the host" do
        store = R::Store.new
        linker = R::Linker.new
        instance = nil
        linker.define_host_function("h", "yield", T::FuncType.new([T::ValueType::I32], [] of T::ValueType)) do |_caller, arguments|
          Fiber.yield
          # The same thread, but another activation.
          instance.not_nil!.call("set", [V.i32(arguments[0].as_i32 + 1)])
          [] of V
        end
        instance = with_locals(<<-WAT, tier, store, linker)
          (import "h" "yield" (func $yield (param i32)))
          (global $g (thread_local mut i32) (i32.const 0))
          (func (export "set") (param i32) (global.set $g (local.get 0)))
          (func (export "run") (param i32) (result i32) (local $n i32)
            (global.set $g (local.get 0))
            (loop $l
              (call $yield (global.get $g))
              (br_if $l (i32.lt_u (local.tee $n (i32.add (local.get $n) (i32.const 1))) (i32.const 50))))
            (global.get $g))
          WAT
        results = Channel(Array(V)).new
        10.times { |i| spawn { results.send(instance.not_nil!.call("run", [V.i32(i * 1000)])) } }
        Array.new(10) { results.receive[0].as_i32 }.sort!.should eq Array.new(10) { |i| i * 1000 + 50 }
      end
    end
  end

  it "belong to the store, whichever instance uses them" do
    store = R::Store.new
    linker = R::Linker.new
    first = with_locals(COUNTER, store: store)
    linker.define_instance("first", first)
    second = with_locals(%[(import "first" "c" (global $c (thread_local mut i32))) (func (export "get") (result i32) (global.get $c))], store: store, linker: linker)
    first.call("add", [V.i32(2)])
    second.call("get").should eq [V.i32(2)]
    elsewhere { first.call("add", [V.i32(5)]); second.call("get") }.should eq [V.i32(5)]
    # Not for other stores, nor as another kind of global.
    expect_raises(Awsm::Error::ImportError) { with_locals(%[(import "first" "c" (global (thread_local mut i32)))], linker: linker) }
    expect_raises(Awsm::Error::ImportError) { with_locals(%[(import "first" "c" (global (mut i32)))], store: store, linker: linker) }
    expect_raises(Awsm::Error::ImportError) { with_locals(%[(import "first" "c" (global (shared mut i32)))], store: store, linker: linker) }
  end

  it "can be made by the host" do
    store = R::Store.new
    linker = R::Linker.new
    global = R::Global.thread_local(store, T::ValueType::I32)
    global.type.thread_local?.should be_true
    global.value.should eq V.i32(0)
    global.value = V.i32(2)
    elsewhere { global.value }.should eq V.i32(0)
    linker.define("h", "g", global)
    instance = with_locals(%[(import "h" "g" (global $g (thread_local mut i32))) (func (export "get") (result i32) (global.get $g))], store: store, linker: linker)
    instance.call("get").should eq [V.i32(2)]

    constant = R::Global.thread_local(store, SHARED_EQ, mutable: false)
    constant.value.null?.should be_true
    expect_raises(Awsm::Error::RuntimeError, "immutable") { constant.value = V.i31_ref(1) }
    expect_raises(Awsm::Error::RuntimeError, "cannot be the type") { R::Global.thread_local(store, T::ValueType::AnyRef) }
    expect_raises(Awsm::Error::RuntimeError, "cannot be the type") { R::Global.thread_local(store, T::ValueType.ref(T::AbstractHeapType::Eq, false, T::Sharedness::Shared)) }
    expect_raises(Awsm::Error::RuntimeError, "needs a store") { R::Global.new(T::GlobalType.new(T::ValueType::I32, true, thread_local: true), V.i32(0)) }
  end

  it "leave nothing of a fiber that ended" do
    budget = R::MemoryBudget.new(1_u64 << 20)
    instance = with_locals(COUNTER, store: R::Store.new(budget))
    used = budget.used
    100.times { |i| elsewhere { instance.call("add", [V.i32(i)]) }.should eq [V.i32(i)] }
    instance.store.thread_locals.size.should eq 0
    budget.used.should eq used
    # Also if it ended by a trap.
    failing = with_locals(%[(global $g (thread_local mut i32) (i32.const 0)) (func (export "f") (global.set $g (i32.const 1)) (unreachable))])
    expect_raises(Awsm::Error::Trap) { elsewhere { failing.call("f") } }
    failing.store.thread_locals.size.should eq 0
  end

  it "let the collector free what a fiber that ended referred to" do
    instance = with_locals(<<-WAT, limits: R::ExecutionLimits.new(max_object_memory: 1_u64 << 20))
      (type $a (shared (array (mut i64))))
      (global $g (thread_local mut (ref null $a)) (ref.null $a))
      (func (export "keep") (result i64)
        (global.set $g (array.new $a (i64.const 7) (i32.const 50000)))
        (array.get $a (global.get $g) (i32.const 49999)))
      WAT
    # Each takes 400 KB, so two fit.
    20.times { elsewhere { GC.collect; instance.call("keep") }.should eq [V.i64(7)] }
  end

  it "keep what their values refer to" do
    instance = with_locals(<<-WAT)
      (type $a (shared (array (mut i32))))
      (global $g (thread_local mut (ref null $a)) (ref.null $a))
      (func (export "set") (param i32) (global.set $g (array.new $a (local.get 0) (i32.const 100))))
      (func (export "get") (result i32) (array.get $a (global.get $g) (i32.const 99)))
      (func (export "garbage") (param i32) (local i32)
        (loop $l (drop (array.new $a (i32.const -1) (i32.const 100)))
          (br_if $l (local.tee 0 (i32.sub (local.get 0) (i32.const 1))))))
      WAT
    done = Channel(Array(V)).new
    20.times do |i|
      spawn do
        instance.call("set", [V.i32(i)])
        Fiber.yield
        instance.call("garbage", [V.i32(1000)])
        GC.collect
        Fiber.yield
        done.send(instance.call("get"))
      end
    end
    Array.new(20) { done.receive[0].as_i32 }.sort!.should eq (0...20).to_a
  end

  it "reuse the places of globals that were collected" do
    store = R::Store.new
    instance = with_locals(COUNTER, store: store)
    instance.call("add", [V.i32(1)])
    # Without that, a fiber would need 32,000 bytes more.
    2000.times do
      R::Global.thread_local(store, T::ValueType::I64).tap do |global|
        global.value.should eq V.i64(0)
        global.value = V.i64(-1)
      end
      GC.collect if rand(100) == 0
    end
    GC.collect
    last = R::Global.thread_local(store, T::ValueType::I64)
    last.value.should eq V.i64(0)
    last.place.offset.should be < 32_000
    instance.call("add", [V.i32(1)]).should eq [V.i32(2)]
  end

  it "do not keep a store because a fiber goes on" do
    stores = Array.new(20) { use_and_drop }
    5.times { GC.collect; Fiber.yield }
    # The stack may still seem to refer to some.
    stores.count(&.value.nil?).should be > 10
  end

  it "count for the limit on memory" do
    globals = String.build { |io| 5000.times { io << "(global (thread_local mut i64) (i64.const 0))" } }
    source = "#{globals} (func (export \"f\") (global.set 4999 (i64.const 1)))"
    limits = R::ExecutionLimits.new(max_total_memory: 200_000_u64)
    instance = with_locals(source, limits: limits)
    instance.call("f")
    elsewhere { instance.call("f") }
    # One takes 80,000 bytes.
    elsewhere do
      instance.call("f")
      expect_raises(Awsm::Error::Trap, "out of memory for thread-local globals") { elsewhere { instance.call("f") } }
      nil
    end
    elsewhere { instance.call("f") }

    budget = R::MemoryBudget.new(100_000_u64)
    instance = with_locals(source, store: R::Store.new(budget))
    instance.call("f")
    expect_raises(Awsm::Error::Trap, "out of memory for thread-local globals") { elsewhere { instance.call("f") } }
  end
end

@[NoInline]
private def use_and_drop : WeakRef(R::Store)
  instance = with_locals(COUNTER)
  instance.call("add", [V.i32(1)]).should eq [V.i32(1)]
  WeakRef.new(instance.store)
end
