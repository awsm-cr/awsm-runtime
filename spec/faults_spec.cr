require "./spec_helper"

# Collects garbage on another thread while the block runs. Overwrites what was freed.
private def while_collecting(&) : Nil
  stop = Atomic(Bool).new(false)
  collected = Channel(Int32).new
  context = Fiber::ExecutionContext::Isolated.new("collector") do
    count = 0
    until stop.get
      GC.collect
      count += 1
      {64, 320}.each { |size| 200.times { GC.malloc_atomic(size).as(UInt8*).fill(size, 0xAA_u8) } }
    end
    collected.send(count)
  end
  begin
    yield
  ensure
    stop.set(true)
    collected.receive.should be > 0
    context.wait
  end
end

describe Awsm::JIT::Faults do
  TIERS.each do |tier|
    it "keeps the objects of a fiber alive while its #{tier} code faults" do
      instance = instantiate(%[(module (memory 1) (func (export "run") (param i32) (result i32) (i32.load (local.get 0))))], tier: tier)
      deadline = Time.instant + 1.second
      while_collecting do
        round = 0
        while Time.instant < deadline
          kept = Array.new(20) { |i| "#{round} #{i}" }
          expect_trap("out of bounds memory access") { instance.call("run", [V.i32(-1)]) }
          kept.each_with_index { |text, i| fail "Lost an object" unless text == "#{round} #{i}" }
          round += 1
        end
      end
    end
  end
end
