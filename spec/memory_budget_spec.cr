require "./spec_helper"

private PAGE = 65_536_u64

private MEMORY = <<-WAT
  (module
    (memory 1)
    (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0))))
  WAT

private ARRAYS = <<-WAT
  (module
    (type $a (array i8))
    (table $kept (export "kept") 100 (ref null $a))
    (func (export "keep") (param i32 i32)
      (table.set $kept (local.get 0) (array.new_default $a (local.get 1))))
    (func (export "waste") (param i32) (local $i i32)
      (loop
        (drop (array.new_default $a (local.get 0)))
        (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1000))))))
  WAT

private def grow(instance : R::ModuleInstance, pages : Int32) : Int32
  instance.call("grow", [V.i32(pages)]).first.as_i32
end

describe R::MemoryBudget do
  it "limits the memories of several stores together" do
    budget = R::MemoryBudget.new(PAGE * 10)
    budget.maximum.should eq PAGE * 10
    first = instantiate(MEMORY, store: R::Store.new(budget))
    second = instantiate(MEMORY, store: R::Store.new(budget))
    budget.used.should eq PAGE * 2
    grow(first, 5).should eq 1
    grow(second, 4).should eq -1
    grow(second, 3).should eq 1
    grow(first, 1).should eq -1
    budget.used.should eq PAGE * 10
    expect_raises(Awsm::Error::RuntimeError, "budget") { instantiate(MEMORY, store: R::Store.new(budget)) }
    # Others are not affected.
    grow(instantiate(MEMORY), 100).should eq 1
  end

  it "keeps the limits of each store" do
    budget = R::MemoryBudget.new(PAGE * 10)
    limits = R::ExecutionLimits.new(max_total_memory: PAGE * 3)
    grow(instantiate(MEMORY, limits, R::Store.new(budget)), 3).should eq -1
    budget.used.should eq PAGE
    expect_raises(Awsm::Error::RuntimeError, "exceed the limit of #{PAGE * 3} bytes") do
      instantiate("(module (memory 4))", limits, R::Store.new(budget))
    end
    budget.used.should eq PAGE
  end

  it "gets back the memory of stores that are not used any more" do
    budget = R::MemoryBudget.new(PAGE * 100)
    1000.times do
      grow(instantiate(MEMORY, store: R::Store.new(budget)), 9).should eq 1
      budget.retire
    end
  end

  it "gets back the memory of stores that only finished fibers knew" do
    budget = R::MemoryBudget.new(PAGE * 1000)
    done = Channel(Nil).new
    200.times do
      store = R::Store.new(budget)
      # The block of the fiber refers to the store.
      spawn { instantiate(MEMORY, store: store); done.send(nil) }
      done.receive
    end
    20.times do
      GC.collect
      break if budget.used < PAGE * 20
      sleep 5.milliseconds
    end
    budget.used.should be < PAGE * 20
  end

  it "does not look for unused memory whenever a guest asks for more" do
    budget = R::MemoryBudget.new(PAGE * 10)
    instance = instantiate(MEMORY, store: R::Store.new(budget))
    grow(instance, 9).should eq 1
    before = GC.prof_stats.gc_no
    1000.times { grow(instance, 1).should eq -1 }
    (GC.prof_stats.gc_no - before).should be < 100
  end

  it "limits garbage collected objects" do
    budget = R::MemoryBudget.new(8_u64 << 20)
    first = instantiate(ARRAYS, store: R::Store.new(budget))
    second = instantiate(ARRAYS, store: R::Store.new(budget))
    3.times { |i| first.call("keep", [V.i32(i), V.i32(1 << 20)]) }
    budget.used.should be >= 3_u64 << 20
    expect_trap("out of garbage collected memory") { 10.times { |i| second.call("keep", [V.i32(i), V.i32(1 << 20)]) } }
    budget.used.should be <= 8_u64 << 20
    # Objects that were dropped make room for others, also in other stores.
    2.times { first.call("waste", [V.i32(100_000)]) }
    10.times { |i| second.call("keep", [V.i32(i), V.i32(0)]) }
    second.call("waste", [V.i32(100_000)])
    first.exports["kept"].should be_a(R::Table)
  end

  it "works for stores on several threads" do
    budget = R::MemoryBudget.new(PAGE * 1000)
    context = Fiber::ExecutionContext::Parallel.new("budget", 4)
    problems = Channel(Exception?).new(16)
    instances = Array(R::ModuleInstance?).new(16, nil)
    16.times do |i|
      context.spawn do
        instance = instantiate(MEMORY, store: R::Store.new(budget))
        20.times { grow(instance, 1).should be > 0 }
        instances[i] = instance
        problems.send(nil)
      rescue ex
        problems.send(ex)
      end
    end
    16.times { problems.receive.should be_nil }
    budget.used.should eq PAGE * 21 * 16
    instances.none?(Nil).should be_true
  end
end
