require "./spec_helper"

private LENGTH = 40_000

# Takes hundreds of thousands of units of work to compile, and calls take none.
private LONG = <<-WAT
  (module
    (func (export "long") (param i32) (result i32) local.get 0 #{"i32.const 1 i32.add " * LENGTH})
    (func (export "short") (result i32) i32.const 7))
  WAT

private def limits(work : Int) : R::ExecutionLimits
  R::ExecutionLimits.new(max_compile_work: work.to_u64)
end

private def compile(source : String, tier = Awsm::JIT::Tier::Automatic) : R::CompiledModule
  R::CompiledModule.new(Awsm::Text::Parser.parse(source), tier)
end

private def works?(instance : R::ModuleInstance) : Bool
  instance.call("long", [V.i32(2)]) == [V.i32(LENGTH + 2)]
end

# Runs the fibers of a spec on one thread, so that they take turns.
private def on_one_thread(&block : -> Nil) : Exception?
  result = Channel(Exception?).new(1)
  Fiber::ExecutionContext::Concurrent.new("compile").spawn do
    block.call
    result.send(nil)
  rescue ex
    result.send(ex)
  end
  result.receive
end

describe "work of compiling in a store" do
  it "is limited in calls, and leaves the module usable" do
    TIERS.each do |tier|
      compiled = compile(LONG, tier)
      instance = R::ModuleInstance.new(R::Store.new, compiled, limits: limits(100_000))
      2.times { expect_raises(Awsm::Error::WorkLimitExceeded, "100000") { instance.call("long", [V.i32(2)]) } }
      works?(R::ModuleInstance.new(R::Store.new, compiled)).should be_true
      # Now it is compiled, which takes no more work.
      works?(instance).should be_true
    end
  end

  it "keeps functions running that were compiled before" do
    instance = R::ModuleInstance.new(R::Store.new, compile(LONG), limits: limits(100_000))
    instance.call("short").should eq [V.i32(7)]
    expect_raises(Awsm::Error::WorkLimitExceeded) { instance.call("long", [V.i32(2)]) }
    # Being called often makes it run into the limit again, which must not show.
    2000.times { instance.call("short").should eq [V.i32(7)] }
  end

  it "adds up for all instances of the store" do
    store = R::Store.new
    source = "(module (func (export \"f\") #{"nop " * 5000}))"
    expect_raises(Awsm::Error::WorkLimitExceeded) do
      100.times { R::ModuleInstance.new(store, Awsm::Text::Parser.parse(source), limits: limits(100_000)) }
    end
    R::ModuleInstance.new(store, Awsm::Text::Parser.parse(source)).call("f")
  end

  it "adds up for siblings, but interrupts only one" do
    store = R::Store.new
    compiled = compile(LONG)
    expect_raises(Awsm::Error::WorkLimitExceeded) { R::ModuleInstance.new(store, compiled, limits: limits(100_000)).call("long", [V.i32(2)]) }
    expect_raises(Awsm::Error::WorkLimitExceeded) { R::ModuleInstance.new(store.sibling, compiled, limits: limits(100_000)) }
    sibling = store.sibling
    store.interrupt
    works?(R::ModuleInstance.new(sibling, compiled)).should be_true
  end

  it "includes validating and evaluating initial values" do
    mod = Awsm::Text::Parser.parse(LONG)
    expect_raises(Awsm::Error::WorkLimitExceeded) { R::ModuleInstance.new(R::Store.new, mod, limits: limits(10_000)) }
    globals = "(module #{"(global i32 (i32.add (i32.const 1) (i32.const 2)))" * 2000})"
    expect_raises(Awsm::Error::WorkLimitExceeded) { R::ModuleInstance.new(R::Store.new, compile(globals), limits: limits(50_000)) }
    R::ModuleInstance.new(R::Store.new, compile(globals), limits: limits(1_000_000))
  end

  it "is limited by strict limits" do
    R::ExecutionLimits.default.max_compile_work.should be_nil
    R::ExecutionLimits.strict.max_compile_work.should eq 100_000_000
    works?(R::ModuleInstance.new(R::Store.new, compile(LONG), limits: R::ExecutionLimits.strict)).should be_true
  end

  it "stops when the store is interrupted by another fiber" do
    TIERS.each do |tier|
      compiled = compile(LONG, tier)
      store = R::Store.new
      instance = R::ModuleInstance.new(store, compiled)
      lazy = compiled.code.entry(0)
      others = 0
      problem = on_one_thread do
        spawn do
          3.times { others += 1; Fiber.yield }
          store.interrupt
        end
        instance.call("long", [V.i32(2)])
      end
      problem.should be_a(R::Interrupted)
      others.should eq 3
      compiled.code.entry(0).should eq lazy
      expect_raises(R::Interrupted) { instance.call("short") }
      works?(R::ModuleInstance.new(R::Store.new, compiled)).should be_true
    end
  end

  it "stops when the store is interrupted by another thread" do
    # Never returns, so that it does not matter how fast it is compiled.
    compiled = compile("(module (func (export \"run\") #{"i32.const 1 drop " * LENGTH} (loop (br 0))))")
    store = R::Store.new
    instance = R::ModuleInstance.new(store, compiled)
    before = store.@compilation.used
    thread = Fiber::ExecutionContext::Isolated.new("interrupt") do
      while store.@compilation.used == before
        Intrinsics.pause
      end
      store.interrupt
    end
    expect_raises(R::Interrupted) { instance.call("run") }
    thread.wait
  end

  it "stops when it is limited from outside" do
    compiled = compile(LONG)
    instance = R::ModuleInstance.new(R::Store.new, compiled)
    limit = Awsm::WorkLimit.new
    problem = on_one_thread do
      spawn { limit.interrupt }
      limit.apply { instance.call("long", [V.i32(2)]) }
    end
    problem.should be_a(Awsm::Error::WorkInterrupted)
    # The store itself was not interrupted.
    works?(instance).should be_true
  end

  it "lets others compile and run the same functions meanwhile" do
    compiled = compile(LONG)
    store = R::Store.new
    instance = R::ModuleInstance.new(store, compiled)
    results = Channel(Bool | Exception).new(12)
    context = Fiber::ExecutionContext::Parallel.new("compile", 4)
    12.times do |i|
      context.spawn do
        results.send(works?(i.even? ? instance : R::ModuleInstance.new(R::Store.new, compiled)))
      rescue ex
        results.send(ex)
      end
    end
    12.times { results.receive.should be_true }
  end
end
