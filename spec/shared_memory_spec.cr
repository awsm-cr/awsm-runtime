require "./spec_helper"

private WAITING = <<-WAT
  (module
    (import "env" "memory" (memory 1 4 shared))
    (func (export "wait") (param i32 i32 i64) (result i32)
      (memory.atomic.wait32 (local.get 0) (local.get 1) (local.get 2)))
    (func (export "wait64") (param i32 i64 i64) (result i32)
      (memory.atomic.wait64 (local.get 0) (local.get 1) (local.get 2)))
    (func (export "notify") (param i32 i32) (result i32)
      (memory.atomic.notify (local.get 0) (local.get 1)))
    (func (export "add") (param i32 i32) (result i32)
      (i32.atomic.rmw.add (local.get 0) (local.get 1)))
    (func (export "load") (param i32) (result i32) (i32.load (local.get 0)))
    (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
    (func (export "size") (result i32) (memory.size)))
  WAT

private NOTIFIED  = [V.i32(0)]
private NOT_EQUAL = [V.i32(1)]
private TIMED_OUT = [V.i32(2)]

private def shared_memory(min = 1, max = 4) : R::Memory
  R::Memory.new(Awsm::Types::Limits.new(min, max), shared: true)
end

private def share(memory : R::Memory, tier, store = R::Store.new, limits = R::ExecutionLimits.default) : R::ModuleInstance
  linker = R::Linker.new
  linker.define("env", "memory", memory)
  instantiate(WAITING, limits, store, linker, tier)
end

# Runs the block in a fiber of its own and returns what tells its result.
private def start(&block : -> T) : Channel(T | Exception) forall T
  result = Channel(T | Exception).new(1)
  spawn do
    result.send(block.call)
  rescue error
    result.send(error)
  end
  result
end

# Runs the block where only one fiber runs at a time, in the order in which they
# were started or last yielded.
private def on_one_thread(&block : ->) : Nil
  done = Channel(Exception?).new(1)
  Fiber::ExecutionContext::Concurrent.new("one thread").spawn do
    block.call
    done.send(nil)
  rescue error
    done.send(error)
  end
  done.receive.try { |error| raise error }
end

# Notifies until *count* fibers were waiting.
private def wake(instance : R::ModuleInstance, address : Int32, count : Int32) : Nil
  while count > 0
    count -= instance.call("notify", [V.i32(address), V.i32(count)])[0].as_i32
    Fiber.yield
  end
end

describe "Shared memories" do
  it "creates shared memories, which need a maximum" do
    memory = shared_memory
    memory.shared?.should be_true
    memory.type.to_s.should contain "shared"
    R::Memory.new(Awsm::Types::Limits.new(1, 4)).shared?.should be_false
    expect_raises(Awsm::Error::RuntimeError, "must have a maximum") do
      R::Memory.new(Awsm::Types::Limits.new(1), shared: true)
    end
  end

  it "does not confuse shared memories with others" do
    {true, false}.each do |shared|
      linker = R::Linker.new
      linker.define("m", "m", R::Memory.new(Awsm::Types::Limits.new(1, 1), shared: shared))
      right, wrong = shared ? {"shared", ""} : {"", "shared"}
      instantiate(%[(module (import "m" "m" (memory 1 1 #{right})))], linker: linker)
      expect_raises(Awsm::Error::ImportError, "incompatible import type") do
        instantiate(%[(module (import "m" "m" (memory 1 1 #{wrong})))], linker: linker)
      end
    end
  end

  TIERS.each do |tier|
    context "with #{tier} code" do
      it "shares one memory between stores" do
        memory = shared_memory
        first, second = share(memory, tier), share(memory, tier)
        first.call("add", [V.i32(8), V.i32(5)]).should eq [V.i32(0)]
        second.call("add", [V.i32(8), V.i32(2)]).should eq [V.i32(5)]
        memory.read(Int32, 8).should eq 7
        first.call("grow", [V.i32(2)]).should eq [V.i32(1)]
        second.call("size").should eq [V.i32(3)]
        second.call("load", [V.i32(3 * 65536 - 4)]).should eq [V.i32(0)]
        expect_trap("out of bounds memory access") { second.call("load", [V.i32(3 * 65536 - 3)]) }
      end

      it "wakes fibers of other stores, those that waited longest first" do
        on_one_thread do
          memory = shared_memory
          order = [] of Int32
          waiting = (0..2).map do |index|
            instance = share(memory, tier)
            start { instance.call("wait", [V.i32(4), V.i32(0), V.i64(-1)]).tap { order << index } }.tap { Fiber.yield }
          end
          other = share(memory, tier)
          other.call("notify", [V.i32(8), V.i32(-1)]).should eq [V.i32(0)]
          other.call("notify", [V.i32(4), V.i32(0)]).should eq [V.i32(0)]
          waiting.each do |result|
            wake(other, 4, 1)
            result.receive.should eq NOTIFIED
          end
          order.should eq [0, 1, 2]
          other.call("notify", [V.i32(4), V.i32(-1)]).should eq [V.i32(0)]
        end
      end

      it "only waits if the memory has the expected value, and no longer than told" do
        memory = shared_memory
        memory.write(8, 0x1_0000_0002_i64)
        instance = share(memory, tier)
        instance.call("wait", [V.i32(8), V.i32(3), V.i64(-1)]).should eq NOT_EQUAL
        instance.call("wait", [V.i32(8), V.i32(2), V.i64(0)]).should eq TIMED_OUT
        instance.call("wait", [V.i32(8), V.i32(2), V.i64(1_000_000)]).should eq TIMED_OUT
        instance.call("wait64", [V.i32(8), V.i64(2), V.i64(-1)]).should eq NOT_EQUAL
        instance.call("wait64", [V.i32(8), V.i64(0x1_0000_0002), V.i64(0)]).should eq TIMED_OUT
        # Who timed out does not wait any more.
        instance.call("notify", [V.i32(8), V.i32(-1)]).should eq [V.i32(0)]
      end

      it "traps for bad addresses before anything else" do
        instance = share(shared_memory, tier)
        expect_trap("unaligned atomic") { instance.call("wait", [V.i32(65538), V.i32(0), V.i64(0)]) }
        expect_trap("unaligned atomic") { instance.call("wait64", [V.i32(4), V.i64(0), V.i64(0)]) }
        expect_trap("unaligned atomic") { instance.call("notify", [V.i32(1), V.i32(0)]) }
        expect_trap("out of bounds memory access") { instance.call("wait", [V.i32(65536), V.i32(0), V.i64(0)]) }
        expect_trap("out of bounds memory access") { instance.call("notify", [V.i32(-4), V.i32(0)]) }
        expect_trap("unaligned atomic") { instance.call("add", [V.i32(65534), V.i32(0)]) }
        expect_trap("out of bounds memory access") { instance.call("add", [V.i32(65536), V.i32(0)]) }
      end

      it "has atomic instructions but no waiting for memories that are not shared" do
        instance = instantiate(<<-WAT, tier: tier)
          (module (memory 1)
            (func (export "add") (result i32) (i32.atomic.rmw.add (i32.const 0) (i32.const 1)))
            (func (export "notify") (result i32) (memory.atomic.notify (i32.const 0) (i32.const 1)))
            (func (export "wait") (result i32) (memory.atomic.wait32 (i32.const 0) (i32.const 0) (i64.const 0))))
          WAT
        instance.call("add").should eq [V.i32(0)]
        instance.call("add").should eq [V.i32(1)]
        instance.call("notify").should eq [V.i32(0)]
        expect_trap("expected shared memory") { instance.call("wait") }
      end

      it "stops waiting when the store is interrupted, but not in other stores" do
        memory = shared_memory
        store = R::Store.new
        stopped, other = share(memory, tier, store), share(memory, tier)
        results = {stopped, other}.map { |instance| start { instance.call("wait", [V.i32(0), V.i32(0), V.i64(-1)]) } }
        Fiber.yield
        store.interrupt
        results[0].receive.should be_a(R::Interrupted)
        wake(other, 0, 1)
        results[1].receive.should eq NOTIFIED
      end

      it "counts waiting towards the instruction limit" do
        limits = R::ExecutionLimits.new(max_instructions: 1_000_000_u64)
        instance = share(shared_memory, tier, limits: limits)
        {-1_i64, Int64::MAX, 1_000_000_000_i64}.each do |timeout|
          expect_raises(R::GasExhausted) { instance.call("wait", [V.i32(0), V.i32(0), V.i64(timeout)]) }
        end
        instance.call("wait", [V.i32(0), V.i32(0), V.i64(1000)]).should eq TIMED_OUT
        instance.call("notify", [V.i32(0), V.i32(-1)]).should eq [V.i32(0)]
      end
    end
  end
end
