require "./spec_helper"

private EXHAUSTED = "call stack exhausted"

# Every way to recurse must end in a trap and never touch memory outside the stack.
describe "recursion" do
  TIERS.each do |tier|
    describe tier do
      it "is stopped for direct calls" do
        expect_trap(EXHAUSTED) { instantiate(%[(module (func $f (export "f") (call $f)))], tier: tier).call("f") }
      end

      it "is stopped for indirect calls" do
        wat = %[(module (table funcref (elem $f)) (func $f (export "f") (call_indirect (i32.const 0))))]
        expect_trap(EXHAUSTED) { instantiate(wat, tier: tier).call("f") }
      end

      it "cannot be caught by the guest" do
        wat = %[(module (func $f (export "f") (block $h (try_table (catch_all $h) (call $f)))))]
        expect_trap(EXHAUSTED) { instantiate(wat, tier: tier).call("f") }
      end

      it "is stopped even if the limit exceeds the stack of the fiber" do
        limits = R::ExecutionLimits.new(max_stack_size: 1_u32 << 30)
        wat = %[(module (func $f (export "f") (call $f)))]
        expect_trap(EXHAUSTED) { instantiate(wat, limits, tier: tier).call("f") }
        channel = Channel(Exception?).new
        spawn do
          instantiate(wat, limits, tier: tier).call("f")
          channel.send(nil)
        rescue ex
          channel.send(ex)
        end
        channel.receive.try(&.message).should eq EXHAUSTED
      end

      it "is stopped across instances" do
        store, linker = R::Store.new, R::Linker.new
        first = instantiate(<<-WAT, store: store, linker: linker, tier: tier)
          (module (table (export "t") 2 funcref) (func (export "f") (call_indirect (i32.const 1))) (elem (i32.const 0) 0))
          WAT
        linker.define_instance("a", first)
        instantiate(<<-WAT, store: store, linker: linker, tier: tier)
          (module (import "a" "t" (table 2 funcref)) (import "a" "f" (func $f)) (func $g (call $f)) (elem (i32.const 1) $g))
          WAT
        expect_trap(EXHAUSTED) { first.call("f") }
      end

      it "is stopped through host functions" do
        linker = R::Linker.new
        instance = nil.as(R::ModuleInstance?)
        linker.define("h", "r", -> { instance.not_nil!.call("f"); nil })
        instance = instantiate(%[(module (import "h" "r" (func $r)) (func (export "f") (call $r)))], linker: linker, tier: tier)
        expect_trap(EXHAUSTED) { instance.not_nil!.call("f") }
      end

      it "continues on the same stack in calls from host functions" do
        linker = R::Linker.new
        instance = nil.as(R::ModuleInstance?)
        linker.define("h", "sum", ->(n : Int32) { instance.not_nil!.call("sum", [V.i32(n)])[0].as_i32 })
        # The operand below the call and the local after it must survive.
        instance = instantiate(<<-WAT, linker: linker, tier: tier)
          (module (import "h" "sum" (func $h (param i32) (result i32)))
            (func (export "sum") (param i32) (result i32) (local i64)
              (local.set 1 (i64.const 0x1234567890))
              (if (i32.eqz (local.get 0)) (then (return (i32.const 0))))
              (i32.add (local.get 0) (call $h (i32.sub (local.get 0) (i32.const 1))))
              (if (i64.ne (local.get 1) (i64.const 0x1234567890)) (then unreachable))))
          WAT
        before = R::ValueStack.count
        instance.not_nil!.call("sum", [V.i32(500)]).should eq [V.i32(500 * 501 // 2)]
        (R::ValueStack.count - before).should be <= 1
      end

      it "makes a larger stack for a nested call that may use more" do
        linker = R::Linker.new
        wat = %[(module (func $f (export "f") (param i32) (result i32)
          (if (result i32) (local.get 0) (then (i32.add (i32.const 1) (call $f (i32.sub (local.get 0) (i32.const 1))))) (else (i32.const 0)))))]
        large = instantiate(wat, tier: tier)
        linker.define("h", "f", ->(n : Int32) { large.call("f", [V.i32(n)])[0].as_i32 })
        limits = R::ExecutionLimits.new(max_stack_size: 4096_u32)
        small = instantiate(%[(module (import "h" "f" (func (param i32) (result i32))) (func (export "g") (param i32) (result i32) (call 0 (local.get 0))))], limits, linker: linker, tier: tier)
        small.call("g", [V.i32(5000)]).should eq [V.i32(5000)]
        expect_trap(EXHAUSTED) { instantiate(wat, limits, tier: tier).call("f", [V.i32(5000)]) }
      end

      it "gives each fiber that a host function starts its own stack" do
        linker = R::Linker.new
        wat = %[(module (func $f (export "f") (param i32) (result i32)
          (if (result i32) (local.get 0) (then (i32.add (i32.const 1) (call $f (i32.sub (local.get 0) (i32.const 1))))) (else (i32.const 0)))))]
        inner = instantiate(wat, tier: tier)
        linker.define("h", "f", ->(n : Int32) {
          results = Channel(Int32).new
          3.times { |i| spawn { results.send(inner.call("f", [V.i32(n + i)])[0].as_i32) } }
          inner.call("f", [V.i32(n)])[0].as_i32 + Array.new(3) { results.receive }.sum
        })
        outer = instantiate(%[(module (import "h" "f" (func (param i32) (result i32))) (func (export "g") (param i32) (result i32) (i32.add (local.get 0) (call 0 (local.get 0)))))], linker: linker, tier: tier)
        outer.call("g", [V.i32(1000)]).should eq [V.i32(5003)]
      end

      it "leaves the instance usable" do
        instance = instantiate(%[(module (func $f (export "f") (call $f)) (func (export "g") (result i32) (i32.const 7)))], tier: tier)
        3.times do
          expect_trap(EXHAUSTED) { instance.call("f") }
          instance.call("g").should eq [V.i32(7)]
        end
      end

      it "takes no stack for tail calls" do
        instance = instantiate(<<-WAT, tier: tier)
          (module (func $f (export "f") (param i32) (result i32)
            (if (result i32) (local.get 0) (then (return_call $f (i32.sub (local.get 0) (i32.const 1)))) (else (i32.const 5)))))
          WAT
        instance.call("f", [V.i32(1_000_000)]).should eq [V.i32(5)]
      end
    end
  end
end

describe R::ValueStack do
  it "keeps few stacks when many fibers are done" do
    instance = instantiate(%[(module (import "h" "wait" (func)) (func (export "f") (call 0)))], linker: (linker = R::Linker.new).tap {
      linker.define("h", "wait", -> { sleep 1.millisecond; nil })
    })
    done = Channel(Nil).new
    200.times { spawn { instance.call("f"); done.send(nil) } }
    200.times { done.receive }
    R::ValueStack.count.should be <= R::ValueStack::MAX_IDLE
  end
end

describe "large functions" do
  it "may use tens of thousands of operands" do
    count = 50_000
    TIERS.each do |tier|
      instance = instantiate(<<-WAT, tier: tier)
        (module (func (export "f") (local i32) #{"local.get 0 i32.const 1 i32.add " * count} #{"drop " * count}))
        WAT
      instance.call("f").should be_empty
    end
  end
end
