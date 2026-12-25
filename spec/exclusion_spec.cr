require "./spec_helper"
require "wait_group"
require "socket"

private THREADS = 6

# Calls the block on several threads at once and returns what went wrong.
private def in_parallel(fibers : Int32 = THREADS * 2, &block : Int32 ->) : Array(String)
  problems = Channel(String?).new(fibers)
  context = Fiber::ExecutionContext::Parallel.new("exclusion", THREADS)
  # Without this, the first fibers may be done before other threads have started.
  running = Atomic(Int32).new(0)
  fibers.times do |id|
    context.spawn do
      running.add(1)
      while running.get < Math.min(fibers, THREADS)
        Intrinsics.pause
      end
      block.call(id)
      problems.send(nil)
    rescue ex
      problems.send("#{ex.class}: #{ex.message}")
    end
  end
  Array.new(fibers) { problems.receive }.compact
end

private def spin(count = 200) : Nil
  count.times { Intrinsics.pause }
end

# Notices when two fibers are in it at the same time.
private class Detector
  @inside = Atomic(Int32).new(0)
  @entered = Atomic(Int32).new(0)
  getter overlaps = Atomic(Int32).new(0)

  def entered : Int32
    @entered.get
  end

  def overlapped? : Bool
    @overlaps.get > 0
  end

  def visit : Nil
    @overlaps.add(1) if @inside.add(1) != 0
    @entered.add(1)
    spin
    @inside.sub(1)
  end
end

# Every function changes something that only one thread may change at a time.
private SHARED = <<-WAT
  (module
    (import "h" "visit" (func $visit))
    (import "h" "pause" (func $pause (param i32)))
    (type $n (struct (field (mut (ref null $n))) (field i32)))
    (global $count (export "count") (mut i64) (i64.const 0))
    (global $list (mut (ref null $n)) (ref.null $n))
    (global $f (export "f") (mut funcref) (ref.func $one))
    (table $t (export "table") 1 100000 funcref)
    (memory (export "memory") 1 1000)
    (elem (i32.const 0) $one)
    (func $one (export "one") (result i32) (i32.const 1))
    (func (export "add") (param $n i32) (result i64)
      (loop $l
        (global.set $count (i64.add (global.get $count) (i64.const 1)))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (global.get $count))
    (func (export "push") (param $n i32) (result i32)
      (loop $l
        (global.set $list (struct.new $n (global.get $list) (local.get $n)))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (i32.const 0))
    (func (export "length") (result i32) (local $at (ref null $n)) (local $s i32)
      (local.set $at (global.get $list))
      (block $end
        (loop $l
          (br_if $end (ref.is_null (local.get $at)))
          (local.set $s (i32.add (local.get $s) (i32.const 1)))
          (local.set $at (struct.get $n 0 (local.get $at)))
          (br $l)))
      (local.get $s))
    (func (export "grow") (param $n i32) (result i32) (local $s i32)
      (drop (table.grow $t (ref.func $one) (i32.const 3)))
      (drop (memory.grow (i32.const 1)))
      (loop $l
        (local.set $s (i32.add (local.get $s) (call_indirect $t (result i32) (i32.sub (table.size $t) (local.get $n)))))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (local.get $s))
    (func (export "visit") (param $n i32) (result i32)
      (loop $l
        (call $visit)
        (call $pause (local.get $n))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (i32.const 0))
    (func (export "forever") (loop $l (br $l))))
  WAT

private def shared_instance(detector = Detector.new, limits = R::ExecutionLimits.default, tier = Awsm::JIT::Tier::Automatic, &pause : Int32 ->) : R::ModuleInstance
  linker = R::Linker.new
  linker.define("h", "visit", -> { detector.visit })
  linker.define("h", "pause", ->(n : Int32) { pause.call(n) })
  instantiate(SHARED, limits: limits, linker: linker, tier: tier)
end

private def shared_instance : R::ModuleInstance
  shared_instance { |_| }
end

describe "a store that several threads use" do
  TIERS.each do |tier|
    it "runs one call at a time in tier #{tier}" do
      instance = shared_instance(tier: tier) { |_| }
      in_parallel do |_|
        20.times { instance.call("add", [V.i32(50_000)]) }
      end.should be_empty
      instance.exports["count"].as(R::Global).value.as_i64.should eq THREADS * 2 * 20 * 50_000
    end
  end

  it "keeps objects, tables and memories intact" do
    instance = shared_instance
    in_parallel do |id|
      50.times do |i|
        case (id + i) % 3
        when 0 then instance.call("push", [V.i32(100)])
        when 1 then instance.call("grow", [V.i32(3)])[0].as_i32.should eq 3
        else        instance.call("length")
        end
      end
    end.should be_empty
    pushes = (THREADS * 2).times.sum { |id| 50.times.count { |i| (id + i) % 3 == 0 } }
    instance.call("length")[0].as_i32.should eq pushes * 100
    grown = (THREADS * 2).times.sum { |id| 50.times.count { |i| (id + i) % 3 == 1 } }
    instance.exports["table"].as(R::Table).size.should eq 1 + grown * 3
    instance.exports["memory"].as(R::Memory).size.should eq 1 + grown
  end

  it "runs host functions one at a time, but others while one waits" do
    detector = Detector.new
    instance = shared_instance(detector) do |n|
      case n % 4
      when 0 then Fiber.yield
      when 1 then sleep 10.microseconds
      when 2 then WaitGroup.wait { |group| group.spawn { spin } }
      end
      detector.visit
    end
    in_parallel do |_|
      instance.call("visit", [V.i32(60)])
    end.should be_empty
    detector.entered.should eq THREADS * 2 * 60 * 2
    detector.overlapped?.should be_false
  end

  it "lets a call from another thread finish while a host function waits for it" do
    reached, answer = Channel(Nil).new, Channel(Int64).new
    instance = shared_instance do |_|
      reached.send(nil)
      answer.receive.should eq 7
    end
    in_parallel(2) do |id|
      if id == 0
        instance.call("visit", [V.i32(1)])
      else
        reached.receive
        answer.send(instance.call("add", [V.i32(7)])[0].as_i64)
      end
    end.should be_empty
  end

  it "is free while a host function waits for a socket" do
    left, right = UNIXSocket.pair
    instance = shared_instance { |_| left.read_byte.should eq 9 }
    in_parallel(2) do |id|
      if id == 0
        instance.call("visit", [V.i32(1)])
      else
        instance.call("add", [V.i32(1)])
        right.write_byte(9)
        right.flush
      end
    end.should be_empty
  end

  it "is free after a call failed" do
    linker = R::Linker.new
    linker.define("h", "fail", -> { Fiber.yield; raise "failed"; nil })
    instance = instantiate(%((module (import "h" "fail" (func $fail)) (func (export "fail") (call $fail)) (func (export "trap") unreachable))), linker: linker)
    in_parallel do |id|
      50.times do
        id.even? ? expect_raises(Exception, "failed") { instance.call("fail") } : expect_trap("unreachable") { instance.call("trap") }
      end
    end.should be_empty
    instance.store.held_by?(Fiber.current).should be_false
  end

  it "can be instantiated in" do
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(SHARED))
    store = R::Store.new
    linker = R::Linker.new
    linker.define("h", "visit", -> { nil })
    linker.define("h", "pause", ->(_n : Int32) { nil })
    in_parallel do |_|
      10.times { R::ModuleInstance.new(store, compiled, linker).call("grow", [V.i32(2)])[0].as_i32.should eq 2 }
    end.should be_empty
  end

  it "protects its tables and globals from the host" do
    instance = shared_instance
    table = instance.exports["table"].as(R::Table)
    global = instance.exports["f"].as(R::Global)
    memory = instance.exports["memory"].as(R::Memory)
    one = instance.exports["one"].as(R::Function)
    in_parallel do |id|
      100.times do |i|
        case (id + i) % 5
        when 0 then instance.call("grow", [V.i32(3)])[0].as_i32.should eq 3
        when 1 then table.grow(1, one.to_value).should_not be_nil
        when 2 then instance.store.function(table[table.size - 1]).should eq one
        when 3 then global.value = table[i % table.size]
        else
          memory.grow(1)
          instance.store.function(global.value).not_nil!.call[0].as_i32.should eq 1
          table[0] = one.to_value
        end
      end
    end.should be_empty
  end

  it "can be interrupted from outside while others wait for it" do
    instance = shared_instance
    started = Atomic(Int32).new(0)
    problems = Channel(Array(String)).new
    spawn do
      problems.send(in_parallel do |_|
        started.add(1)
        expect_raises(R::Interrupted) { instance.call("forever") }
      end)
    end
    until started.get == THREADS * 2
      Fiber.yield
    end
    instance.store.interrupt
    problems.receive.should be_empty
  end

  it "takes turns with code that never waits" do
    instance = shared_instance
    problems = Channel(Array(String)).new
    spawn do
      problems.send(in_parallel(3) { |_| expect_raises(R::Interrupted) { instance.call("forever") } })
    end
    20.times { instance.call("add", [V.i32(1)]) }
    instance.store.interrupt
    problems.receive.should be_empty
  end

  it "does not deadlock with another that calls back" do
    # Each instance calls the other one, so two calls take the stores in opposite order.
    instances = [] of R::ModuleInstance
    detectors = [Detector.new, Detector.new]
    2.times do |i|
      linker = R::Linker.new
      linker.define("h", "other", ->(n : Int32) do
        detectors[i].visit
        Fiber.yield if n % 5 == 0
        detectors[i].visit
        instances[1 - i].call("run", [V.i32(n)])
        detectors[i].visit
      end)
      instances << instantiate(<<-WAT, linker: linker)
        (module (import "h" "other" (func $other (param i32)))
          (func (export "run") (param i32) (if (local.get 0) (then (call $other (i32.sub (local.get 0) (i32.const 1)))))))
        WAT
    end
    in_parallel do |id|
      30.times { instances[id % 2].call("run", [V.i32(12)]) }
    end.should be_empty
    detectors.any?(&.overlapped?).should be_false
    instances.any?(&.store.held_by?(Fiber.current)).should be_false
  end

  it "shares a memory with threads that have stores of their own" do
    memory = R::Memory.new(Awsm::Types::Limits.new(1, 2), shared: true)
    linker = R::Linker.new
    linker.define("h", "m", memory)
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(<<-WAT))
      (module (import "h" "m" (memory 1 2 shared))
        (func (export "wait") (result i32) (memory.atomic.wait32 (i32.const 0) (i32.const 0) (i64.const -1)))
        (func (export "wake") (result i32) (i32.atomic.store (i32.const 0) (i32.const 1)) (memory.atomic.notify (i32.const 0) (i32.const -1))))
      WAT
    shared = R::ModuleInstance.new(R::Store.new, compiled, linker)
    in_parallel(4) do |id|
      # The first three wait in one store, where the last can still run.
      id < 3 ? shared.call("wait")[0].as_i32.should(be <= 1) : (sleep 5.milliseconds; shared.call("wake"))
    end.should be_empty
  end
end

describe "something of the host" do
  it "can be used by several threads before it belongs to a store" do
    type = Awsm::Types::TableType.new(Awsm::Types::Limits.new(1, 100_000), Awsm::Types::ValueType::ExternRef)
    table = R::Table.new(type, V.extern_ref(5))
    linker = R::Linker.new
    linker.define("h", "t", table)
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(<<-WAT))
      (module (import "h" "t" (table $t 1 100000 externref))
        (func (export "grow") (result i32) (table.grow $t (ref.null extern) (i32.const 1))))
      WAT
    store = R::Store.new
    in_parallel do |id|
      200.times do |i|
        if id < 2 && i == 100
          R::ModuleInstance.new(store, compiled, linker).call("grow")
        else
          table.grow(1, V.extern_ref(5)).should_not be_nil
          table[0].as_extern_ref.should eq 5
        end
      end
    end.should be_empty
    table.size.should eq 1 + THREADS * 2 * 200
  end

  it "belongs to one store if it is a table or holds references" do
    table = R::Table.new(Awsm::Types::TableType.new(Awsm::Types::Limits.new(1), Awsm::Types::ValueType::ExternRef))
    reference = R::Global.new(Awsm::Types::GlobalType.new(Awsm::Types::ValueType::ExternRef, true), V.extern_ref(1))
    number = R::Global.new(Awsm::Types::GlobalType.new(Awsm::Types::ValueType::I32, true), V.i32(1))
    {"(table 1 externref)" => table, "(global (mut externref))" => reference, "(global (mut i32))" => number}.each do |type, value|
      linker = R::Linker.new
      linker.define("h", "x", value)
      source = %((module (import "h" "x" #{type})))
      store = R::Store.new
      2.times { instantiate(source, store: store, linker: linker) }
      if value == number
        instantiate(source, linker: linker)
      else
        expect_raises(Awsm::Error::ImportError, "belongs to another store") { instantiate(source, linker: linker) }
      end
    end
  end

  it "cannot carry references from one store to another" do
    source = %((module (table (export "t") 1 funcref) (global (export "g") (mut funcref) (ref.null func))
      (func $f (export "f")) (func (export "take") (param funcref))))
    one, other = instantiate(source), instantiate(source)
    foreign = one.exports["f"].as(R::Function).to_value
    expect_raises(Awsm::Error::RuntimeError, "another store") { other.exports["t"].as(R::Table)[0] = foreign }
    expect_raises(Awsm::Error::RuntimeError, "another store") { other.exports["g"].as(R::Global).value = foreign }
    expect_raises(Awsm::Error::RuntimeError, "another store") { other.call("take", [foreign]) }
    expect_raises(Awsm::Error::RuntimeError, "another store") { other.store.function(foreign) }

    # What belongs to no store yet is checked when it is imported.
    table = R::Table.new(Awsm::Types::TableType.new(Awsm::Types::Limits.new(1), Awsm::Types::ValueType::FuncRef), foreign)
    linker = R::Linker.new
    linker.define("h", "t", table)
    import = %((module (import "h" "t" (table 1 funcref))))
    expect_raises(Awsm::Error::ImportError, "another store") { instantiate(import, linker: linker) }
    instantiate(import, store: one.store, linker: linker)
    table[0].should eq foreign
  end
end
