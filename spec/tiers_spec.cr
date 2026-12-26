require "./spec_helper"

# Loops with values of every kind, whatever may surround a loop, and whatever may
# happen in one.
private PROGRAMS = <<-WAT
  (module
    (type $node (struct (field (ref null $node)) (field i32)))
    (tag $e (param i32))
    (memory (export "memory") 1 20)
    (func $double (param i32) (result i32) (i32.mul (local.get 0) (i32.const 2)))
    (func (export "numbers") (param $n i32) (result i64) (local $s i64) (local $f f32) (local $d f64) (local $v v128)
      (loop $l
        (local.set $s (i64.add (i64.rotl (local.get $s) (i64.const 1)) (i64.extend_i32_u (local.get $n))))
        (local.set $f (f32.add (local.get $f) (f32.const 0.5)))
        (local.set $d (f64.sub (local.get $d) (f64.convert_i32_u (local.get $n))))
        (local.set $v (i32x4.add (local.get $v) (i32x4.splat (local.get $n))))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (i64.xor
        (i64.xor (local.get $s) (i64.reinterpret_f64 (local.get $d)))
        (i64.xor (i64.extend_i32_u (i32.reinterpret_f32 (local.get $f))) (i64x2.extract_lane 1 (local.get $v)))))
    (func (export "parameters") (param $n i32) (result i64)
      (i32.const 7) (i64.const 1) (local.get $n)
      (loop $l (param i64 i32) (result i64)
        (local.set $n)
        (i64.mul (i64.const 3))
        (i32.sub (local.get $n) (i32.const 1))
        (br_if $l (local.get $n))
        (drop))
      (i64.add (i64.const 1))
      (local.set $n (i32.const 0))
      (block $b (param i32 i64) (result i64) (i64.extend_i32_u (i32.wrap_i64)) (i64.add (i64.extend_i32_u (local.get $n))) (br $b)))
    (func (export "nested") (param $n i32) (result i64) (local $i i32) (local $j i32) (local $s i64)
      (loop $outer
        (local.set $j (i32.const 0))
        (loop $inner
          (local.set $s (i64.add (i64.mul (local.get $s) (i64.const 31)) (i64.extend_i32_u (i32.add (local.get $i) (local.get $j)))))
          (br_if $inner (i32.lt_u (local.tee $j (i32.add (local.get $j) (i32.const 1))) (i32.const 5))))
        (br_if $outer (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
      (local.get $s))
    (func $recurse (export "recursive") (param $n i32) (result i64) (local $i i32) (local $s i64)
      (if (i32.eqz (local.get $n)) (then (return (i64.const 1))))
      (loop $l
        (local.set $s (i64.add (local.get $s) (call $recurse (i32.shr_u (local.get $n) (i32.const 2)))))
        (br_if $l (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 3))))
      (local.get $s))
    (func (export "throwing") (param $n i32) (result i64) (local $s i32)
      (loop $l
        (local.set $s (i32.add (local.get $s)
          (block $h (result i32) (try_table (result i32) (catch $e $h)
            (loop $inner (result i32)
              (if (i32.and (local.get $n) (i32.const 1)) (then (throw $e (local.get $n))))
              (call $double (local.get $n)))))))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (i64.extend_i32_u (local.get $s)))
    (func (export "objects") (param $n i32) (result i64) (local $l (ref null $node)) (local $s i64)
      (loop $m
        (local.set $l (struct.new $node (local.get $l) (local.get $n)))
        (br_if $m (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (loop $w
        (local.set $s (i64.add (i64.shl (local.get $s) (i64.const 1)) (i64.extend_i32_u (struct.get $node 1 (local.get $l)))))
        (br_if $w (i32.eqz (ref.is_null (local.tee $l (struct.get $node 0 (local.get $l)))))))
      (local.get $s))
    (func (export "growing") (param $n i32) (result i64) (local $s i32)
      (loop $l
        (if (i32.eqz (i32.rem_u (local.get $n) (i32.const 100))) (then (drop (memory.grow (i32.const 1)))))
        (i32.store (i32.sub (i32.mul (memory.size) (i32.const 65536)) (i32.const 4)) (local.get $n))
        (local.set $s (i32.add (local.get $s) (i32.load (i32.const 65532))))
        (br_if $l (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))
      (i64.extend_i32_u (local.get $s)))
    (func (export "trapping") (param $n i32) (result i64) (local $s i64)
      (loop $l
        (local.set $s (i64.add (local.get $s) (i64.div_u (i64.const 1000) (i64.extend_i32_u (local.get $n)))))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $l))
      (local.get $s)))
  WAT

private NAMES = {"numbers", "parameters", "nested", "recursive", "throwing", "objects", "growing", "trapping"}

private def switching(after : Int32, & : -> T) : T forall T
  before = Awsm::JIT::ModuleCode.optimize_after
  Awsm::JIT::ModuleCode.optimize_after = after
  begin
    yield
  ensure
    Awsm::JIT::ModuleCode.optimize_after = before
  end
end

# The result of a call, or what it failed with, and the instructions it took.
private def outcome(instance : R::ModuleInstance, name : String, argument : Int32) : {String, Int64}
  meter = R::Meter.new(1_u64 << 40)
  result = begin
    R::Meter.use(meter) { instance.call(name, [V.i32(argument)]).map(&.as_i64).to_s }
  rescue ex : Awsm::Error::Trap
    "#{ex.message} in #{ex.backtrace?.try(&.first(1))}"
  end
  {result.gsub(/0x[0-9a-f]+/, "address"), meter.remaining}
end

describe "changing from baseline to optimized code" do
  it "happens in the middle of loops, after any number of iterations" do
    {R::ExecutionLimits.default, R::ExecutionLimits.new(max_instructions: 1_u64 << 40)}.each do |limits|
      expected = NAMES.map { |name| outcome(instantiate(PROGRAMS, limits, tier: Awsm::JIT::Tier::Baseline), name, 300) }
      {1, 2, 3, 7, 100, 299, 300, 1000}.each do |after|
        switching(after) do
          NAMES.each_with_index do |name, index|
            outcome(instantiate(PROGRAMS, limits, tier: Awsm::JIT::Tier::Synchronous), name, 300).should eq(expected[index]), "#{name} after #{after}"
          end
          # Functions that are optimized already, and loops that still are not.
          instance = instantiate(PROGRAMS, limits, tier: Awsm::JIT::Tier::Synchronous)
          3.times do
            {"recursive", "nested", "numbers", "throwing"}.each { |name| outcome(instance, name, 300).should eq expected[NAMES.index!(name)] }
          end
        end
      end
    end
  end

  it "happens in a function that is only called once" do
    instance = instantiate(PROGRAMS, tier: Awsm::JIT::Tier::Synchronous)
    index = 1
    lazy = instance.code.entry(index)
    instance.call("numbers", [V.i32(10)])
    baseline = instance.code.entry(index)
    baseline.should_not eq lazy
    instance.call("numbers", [V.i32(100_000)])
    optimized = instance.code.entry(index)
    optimized.should_not eq baseline
    instance.code.optimize(index).should eq optimized
  end

  it "happens in outer activations of a function that inner ones made hot" do
    switching(50) do
      expected = outcome(instantiate(PROGRAMS, tier: Awsm::JIT::Tier::Baseline), "recursive", 100_000)
      outcome(instantiate(PROGRAMS, tier: Awsm::JIT::Tier::Synchronous), "recursive", 100_000).should eq expected
    end
  end

  it "happens while the program runs" do
    [nil, 1_u64 << 40].each do |gas|
      limits = R::ExecutionLimits.new(max_instructions: gas)
      expected = NAMES.map { |name| outcome(instantiate(PROGRAMS, limits, tier: Awsm::JIT::Tier::Baseline), name, 3000) }
      {1, 5, 100}.each do |after|
        switching(after) do
          20.times do
            instance = instantiate(PROGRAMS, limits)
            NAMES.each_with_index { |name, index| outcome(instance, name, 3000).should eq(expected[index]), "#{name} after #{after}" unless name == "growing" }
          end
        end
      end
    end
  end

  it "reaches a loop that is running" do
    # Only baseline code counts.
    counts = [] of Int32
    countdown = nil.as(Proc(Int32)?)
    linker = R::Linker.new
    linker.define("", "done", -> do
      counts << countdown.not_nil!.call
      counts.size == 100_000 || (counts.size > 1 && counts[-1] == counts[-2]) ? 1 : 0
    end)
    instance = instantiate(<<-WAT, linker: linker)
      (module
        (import "" "done" (func $done (result i32)))
        (func (export "run") (local $n i32)
          (loop $l
            (local.set $n (i32.add (local.get $n) (i32.const 1)))
            (br_if $l (i32.rem_u (local.get $n) (i32.const 1000)))
            (br_if $l (i32.eqz (call $done))))))
      WAT
    countdown = -> { instance.function_pointer(1_u32).value.countdown }
    instance.call("run")
    counts.size.should be < 100_000
  end

  it "is up to the calling thread if work is limited" do
    limits = R::ExecutionLimits.new(max_compile_work: 1_000_000_u64)
    instance = instantiate(PROGRAMS, limits)
    instance.call("numbers", [V.i32(10)])
    baseline = instance.code.entry(1)
    instance.call("numbers", [V.i32(100_000)])
    instance.code.entry(1).should_not eq baseline
  end

  it "keeps up with memory that grows while a function is compiled" do
    # Its size is in a register if every access has to be checked.
    TIERS.each do |tier|
      instance = instantiate(<<-WAT, tier: tier)
        (module
          (memory (export "memory") i64 1 4)
          (func (export "run") (result i32) (local $before i64)
            (local.set $before (memory.size))
            (drop (call $long (i32.load8_u (i64.const 0))))
            (i32.add (i32.wrap_i64 (i64.sub (memory.size) (local.get $before))) (i32.load8_u (i64.const 65536))))
          (func $long (param i32) (result i32) local.get 0 #{"i32.const 1 i32.add " * 40_000}))
        WAT
      memory = instance.export?("memory").as(R::Memory)
      done = Channel(Array(V) | Exception).new(1)
      context = Fiber::ExecutionContext::Concurrent.new("compile")
      context.spawn do
        # Runs as soon as the compiler lets others run.
        context.spawn { memory.grow(1) }
        done.send(instance.call("run"))
      rescue ex
        done.send(ex)
      end
      done.receive.should eq [V.i32(1)]
    end
  end
end
