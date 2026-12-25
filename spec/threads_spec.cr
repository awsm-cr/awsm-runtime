require "./spec_helper"
require "wait_group"

private STRESS = <<-WAT
  (module
    (import "h" "back" (func $back (param i32) (result i32)))
    (type $n (struct (field (ref null $n)) (field i32)))
    (type $a (array (mut i32)))
    (tag $e (param i32))
    (memory 1 4) (table 4 funcref) (elem (i32.const 0) $fib $boom)
    (global $g (mut (ref null $n)) (ref.null $n))
    (func $fib (export "fib") (param i32) (result i32)
      (if (result i32) (i32.lt_s (local.get 0) (i32.const 2)) (then (local.get 0))
        (else (i32.add (call $fib (i32.sub (local.get 0) (i32.const 1))) (call $fib (i32.sub (local.get 0) (i32.const 2)))))))
    (func $boom (param i32) (result i32) unreachable)
    (func (export "list") (param $c i32) (result i32) (local $l (ref null $n)) (local $s i32)
      (loop $m
        (local.set $l (struct.new $n (local.get $l) (local.get $c)))
        (global.set $g (local.get $l))
        (br_if $m (local.tee $c (i32.sub (local.get $c) (i32.const 1)))))
      (loop $w
        (local.set $s (i32.add (local.get $s) (struct.get $n 1 (local.get $l))))
        (br_if $w (i32.eqz (ref.is_null (local.tee $l (struct.get $n 0 (local.get $l)))))))
      (local.get $s))
    (func (export "array") (param i32) (result i32) (local $x (ref $a)) (local $i i32) (local $s i32)
      (local.set $x (array.new $a (i32.const 3) (local.get 0)))
      (loop $l
        (local.set $s (i32.add (local.get $s) (array.get $a (local.get $x) (local.get $i))))
        (br_if $l (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get 0))))
      (local.get $s))
    (func (export "throw") (param i32) (result i32) (local $i i32) (local $s i32)
      (loop $l
        (local.set $s (i32.add (local.get $s) (block $h (result i32) (try_table (catch $e $h) (throw $e (local.get $i))) (unreachable))))
        (br_if $l (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get 0))))
      (local.get $s))
    (func (export "trap") (param i32) (result i32) (call_indirect (param i32) (result i32) (local.get 0) (i32.const 1)))
    (func (export "deep") (param i32) (result i32) (call_ref $f (local.get 0) (ref.func $rec)))
    (type $f (func (param i32) (result i32)))
    (elem declare func $rec)
    (func $rec (param i32) (result i32) (i32.add (i32.const 1) (call $rec (local.get 0))))
    (func (export "nest") (param i32) (result i32) (if (result i32) (local.get 0) (then (i32.add (i32.const 1) (call $back (i32.sub (local.get 0) (i32.const 1))))) (else (i32.const 0))))
    (func (export "mem") (param i32) (result i32) (local $i i32)
      (loop $l (i32.store (local.get $i) (local.get 0)) (br_if $l (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 4))) (i32.const 65536))))
      (drop (memory.grow (i32.const 1)))
      (i32.add (i32.load (i32.const 65532)) (i32.load (i32.const 65536)))))
  WAT

# Runs the block on several threads, twice on each, and collects what went wrong.
private def on_threads(threads : Int32, &block : Int32 ->) : Array(String)
  problems = Channel(String?).new
  context = Fiber::ExecutionContext::Parallel.new("stress", threads)
  (threads * 2).times do |id|
    context.spawn do
      block.call(id)
      problems.send(nil)
    rescue ex
      problems.send("#{ex.class}: #{ex.message}")
    end
  end
  Array.new(threads * 2) { problems.receive }.compact
end

# Uses an instance in ways that touch what threads share: code that is compiled or
# replaced, value stacks, the garbage collector and exceptions.
private def exercise(compiled : R::CompiledModule, random : Random) : Nil
  store = R::Store.new
  linker = R::Linker.new
  instances = [] of R::ModuleInstance
  linker.define("h", "back", ->(n : Int32) {
    Fiber.yield if n % 7 == 0
    instances[0].call("nest", [V.i32(n)])[0].as_i32
  })
  limits = random.next_bool ? R::ExecutionLimits.new(max_object_memory: 4_u64 << 20) : R::ExecutionLimits.default
  instance = R::ModuleInstance.new(store, compiled, linker, limits)
  instances << instance
  call = ->(name : String, argument : Int32) { instance.call(name, [V.i32(argument)])[0].as_i32 }
  30.times do
    n = random.rand(1..300)
    case random.rand(9)
    when 0 then call.call("fib", 18).should eq 2584
    when 1 then call.call("list", n * 10).should eq n * 10 * (n * 10 + 1) // 2
    when 2 then call.call("array", n * 100).should eq n * 300
    when 3 then call.call("throw", n).should eq n * (n - 1) // 2
    when 4 then expect_raises(Awsm::Error::Trap) { call.call("trap", 1) }
    when 5 then expect_raises(Awsm::Error::Trap) { call.call("deep", 1) }
    when 6 then call.call("nest", n % 100).should eq n % 100
    when 7 then R::ModuleInstance.new(store, compiled, linker).call("mem", [V.i32(77)])[0].as_i32.should eq 77
    else        random.rand(40) == 0 ? GC.collect : Fiber.yield
    end
  end
end

describe "instances on several threads" do
  it "share compiled modules" do
    shared = Awsm::JIT::Tier.values.map { |tier| R::CompiledModule.new(Awsm::Text::Parser.parse(STRESS), tier) }
    on_threads(6) do |id|
      random = Random.new(id)
      12.times { exercise(shared.sample(random), random) }
    end.should be_empty
  end

  it "compile modules of their own" do
    on_threads(6) do |id|
      random = Random.new(id)
      12.times { exercise(R::CompiledModule.new(Awsm::Text::Parser.parse(STRESS)), random) }
    end.should be_empty
  end

  it "call a function for the first time at once" do
    mod = Awsm::Text::Parser.parse(STRESS)
    20.times do
      compiled = R::CompiledModule.new(mod)
      ready = WaitGroup.new(12)
      on_threads(6) do |_|
        ready.done
        ready.wait
        linker = R::Linker.new
        linker.define("h", "back", ->(n : Int32) { n })
        instance = R::ModuleInstance.new(R::Store.new, compiled, linker)
        instance.call("fib", [V.i32(10)])[0].as_i32.should eq 55
      end.should be_empty
    end
  end
end
