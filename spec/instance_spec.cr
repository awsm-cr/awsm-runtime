require "./spec_helper"

describe R::ModuleInstance do
  it "calls exports and reports wrong names" do
    instance = instantiate(%[(module (memory (export "m") 1) (func (export "f") (param i32) (result i32) (local.get 0)))])
    instance.call("f", [V.i32(3)]).should eq [V.i32(3)]
    instance.exports.keys.should eq ["m", "f"]
    instance.export?("x").should be_nil
    expect_raises(Awsm::Error::ExportNotFound) { instance.call("x") }
    expect_raises(Awsm::Error::NotAFunction) { instance.call("m") }
  end

  it "rejects invalid modules" do
    mod = Awsm::Text::Parser.parse(%[(module (func (result i32) (i64.const 1)))])
    expect_raises(Awsm::Error::ValidationError) { R::ModuleInstance.new(R::Store.new, mod) }
  end

  it "runs code that was compiled in advance" do
    {nil, 1_000_u64}.each do |instructions|
      compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(%[(module (func (export "f") (param i32) (result i32) (i32.add (local.get 0) (i32.const 1))))]))
      compiled.precompile(metered: !instructions.nil?)
      code = compiled.code(metered: !instructions.nil?)
      optimized = code.compiled?(0)
      optimized.should_not be_nil
      instance = R::ModuleInstance.new(R::Store.new, compiled, limits: R::ExecutionLimits.new(max_instructions: instructions))
      instance.call("f", [V.i32(3)]).should eq [V.i32(4)]
      code.optimize(0).should eq optimized
    end
  end

  it "assigns the result of an operation to one of its operands" do
    TIERS.each do |tier|
      instance = instantiate(<<-WAT, tier: tier)
        (module
          (func (export "first") (param i32 i32 i32) (result i32)
            (local.set 0 (select (local.get 0) (local.get 1) (local.get 2))) (local.get 0))
          (func (export "second") (param i32 i32 i32) (result i32)
            (local.set 1 (select (local.get 0) (local.get 1) (local.get 2))) (local.get 1))
          (func (export "vectors") (param i32 i32 i32) (result i32) (local v128 v128)
            (local.set 3 (i32x4.splat (local.get 0)))
            (local.set 4 (i32x4.splat (local.get 1)))
            (local.set 4 (select (local.get 3) (local.get 4) (local.get 2)))
            (local.set 3 (v128.andnot (local.get 4) (local.get 3)))
            (i32.add (i32x4.extract_lane 0 (local.get 3)) (i32x4.extract_lane 0 (local.get 4)))))
        WAT
      {"first", "second"}.each do |name|
        instance.call(name, [V.i32(7), V.i32(9), V.i32(1)]).should eq [V.i32(7)]
        instance.call(name, [V.i32(7), V.i32(9), V.i32(0)]).should eq [V.i32(9)]
      end
      instance.call("vectors", [V.i32(7), V.i32(9), V.i32(1)]).should eq [V.i32(7)]
      instance.call("vectors", [V.i32(7), V.i32(8), V.i32(0)]).should eq [V.i32(16)]
    end
  end

  it "shares compiled code but not state" do
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(<<-WAT))
      (module (global $g (mut i32) (i32.const 0))
        (func (export "next") (result i32) (global.set $g (i32.add (global.get $g) (i32.const 1))) (global.get $g)))
      WAT
    first, second = R::ModuleInstance.new(R::Store.new, compiled), R::ModuleInstance.new(R::Store.new, compiled)
    entry = compiled.code.entry(0)
    first.call("next").should eq [V.i32(1)]
    compiled.code.entry(0).should_not eq entry
    entry = compiled.code.entry(0)
    second.call("next").should eq [V.i32(1)]
    compiled.code.entry(0).should eq entry
    first.call("next").should eq [V.i32(2)]
  end

  it "keeps what it needs alive and frees the rest" do
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(<<-WAT))
      (module (memory 1) (func (export "f") (result i32) (i32.store (i32.const 0) (i32.const 1)) (i32.load (i32.const 0))))
      WAT
    # Each memory reserves 4 GiB of address space, so leaks would soon show.
    20_000.times { R::ModuleInstance.new(R::Store.new, compiled).call("f").should eq [V.i32(1)] }
  end

  it "compiles many modules" do
    1_000.times { |i| instantiate(%[(module (func (export "f") (result i32) (i32.const #{i})))]).call("f").should eq [V.i32(i)] }
  end

  it "keeps objects alive that only globals, tables or other objects refer to" do
    instances = Array.new(50) do
      instantiate(<<-WAT)
        (module (type $s (struct (field (mut i32)))) (type $a (array (mut (ref null $s))))
          (global $g (ref $s) (struct.new $s (i32.const 1)))
          (global $m (mut (ref null $s)) (ref.null $s))
          (global $a (ref $a) (array.new $a (struct.new $s (i32.const 3)) (i32.const 2)))
          (table $t 1 (ref null $s))
          (elem $e (ref $s) (struct.new $s (i32.const 5)))
          (func (export "set")
            (global.set $m (struct.new $s (i32.const 2)))
            (table.set $t (i32.const 0) (struct.new $s (i32.const 4))))
          (func (export "sum") (result i32)
            (i32.add (struct.get $s 0 (global.get $g))
              (i32.add (struct.get $s 0 (global.get $m))
                (i32.add (struct.get $s 0 (array.get $a (global.get $a) (i32.const 1)))
                  (struct.get $s 0 (table.get $t (i32.const 0)))))))
          (func (export "segment") (result i32)
            (table.init $t $e (i32.const 0) (i32.const 0) (i32.const 1))
            (struct.get $s 0 (table.get $t (i32.const 0))))
          (func (export "garbage") (local $i i32)
            (loop (drop (struct.new $s (i32.const 99)))
              (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 20000))))))
        WAT
    end
    instances.each(&.call("set"))
    GC.collect
    instances.each(&.call("garbage"))
    instances.each(&.call("sum").should eq [V.i32(10)])
    instances.each(&.call("segment").should eq [V.i32(5)])
  end

  TIERS.each do |tier|
    it "runs functions larger than what an instruction can reach across (#{tier})" do
      step = "(local.set 0 (i64.xor (i64.mul (local.get 0) (i64.const 7)) (i64.rotl (i64.const 7) (local.get 0))))"
      instance = instantiate(<<-WAT, tier: tier)
        (module
          (func (export "run") (param i64 i32) (result f64 v128 i64) (local f64 v128)
            (local.set 2 (f64.const 3.14159))
            (local.set 3 (v128.const i64x2 0x123456789ABCDEF0 0x7EDCBA9876543210))
            (if (local.get 1) (then #{step * 60_000}))
            (local.get 2) (local.get 3) (local.get 0)))
        WAT
      value = 5_u64
      60_000.times { value = value &* 7 ^ 7_u64.rotate_left(value & 63) }
      vector = instantiate(%[(module (func (export "v") (result v128) (v128.const i64x2 0x123456789ABCDEF0 0x7EDCBA9876543210)))]).call("v")
      { {0, 5_u64}, {1, value} }.each do |enter, result|
        instance.call("run", [V.i64(5), V.i32(enter)]).should eq [V.f64(3.14159), vector[0], V.i64(result.to_i64!)]
      end
    end

    it "reports the calls that led to a trap (#{tier})" do
      instance = instantiate(%[(module (func (export "f") nop call 1) (func call 2) (func nop nop unreachable))], tier: tier)
      trap = expect_trap("unreachable") { instance.call("f") }
      trap.frames.should eq({ {2_u32, 2_u32}, {1_u32, 0_u32}, {0_u32, 1_u32} }.map { |at| R::StackFrame.new(*at, instance.compiled.module) }.to_a)
    end

    it "keeps objects alive that only running code refers to (#{tier})" do
      instance = instantiate(<<-WAT, tier: tier)
        (module (type $n (struct (field i32) (field (ref null $n))))
          (func (export "f") (param $count i32) (result i64) (local $l (ref null $n)) (local $i i32) (local $s i64)
            (loop $a
              (local.set $l (struct.new $n (local.get $i) (local.get $l)))
              (drop (struct.new $n (i32.const 0) (ref.null $n)))
              (br_if $a (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count))))
            (loop $b
              (local.set $s (i64.add (local.get $s) (i64.extend_i32_u (struct.get $n 0 (local.get $l)))))
              (br_if $b (i32.eqz (ref.is_null (local.tee $l (struct.get $n 1 (local.get $l)))))))
            (local.get $s)))
        WAT
      instance.call("f", [V.i32(500_000)]).should eq [V.i64(500_000_i64 * 499_999 // 2)]
    end

    it "unwinds to handlers in callers (#{tier})" do
      instance = instantiate(<<-WAT, tier: tier)
        (module (tag $e (param i32)) (func $t (param i32) (throw $e (local.get 0)))
          (func (export "f") (result i32) (local i32)
            (loop $l
              (local.set 0 (i32.add (i32.const 1) (block $h (result i32)
                (try_table (catch $e $h) (call $t (local.get 0))) (i32.const -1))))
              (br_if $l (i32.lt_s (local.get 0) (i32.const 10000))))
            (local.get 0)))
        WAT
      instance.call("f").should eq [V.i32(10000)]
    end

    it "lets other fibers run during long loops (#{tier})" do
      instance = instantiate(<<-WAT, tier: tier)
        (module (func (export "f") (local i64)
          (loop (br_if 0 (i64.lt_u (local.tee 0 (i64.add (local.get 0) (i64.const 1))) (i64.const 20000000))))))
        WAT
      ticks, running = 0, true
      done = Channel(Nil).new
      spawn do
        while running
          ticks += 1
          Fiber.yield
        end
      end
      spawn do
        instance.call("f")
        running = false
        done.send(nil)
      end
      done.receive
      ticks.should be > 10
    end
  end
end
