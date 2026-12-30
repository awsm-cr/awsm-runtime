require "./spec_helper"

private def prepare(instance, name)
  R::PreparedCall.new(instance.exports[name].as(R::Function))
end

describe R::PreparedCall do
  it "passes numbers and vectors as bits" do
    instance = instantiate(<<-WAT)
      (module
        (func (export "sub") (param i32 i64) (result i64) (i64.sub (i64.extend_i32_s (local.get 0)) (local.get 1)))
        (func (export "high") (param v128 i32) (result i64) (i64x2.extract_lane 1 (local.get 0)))
        (func (export "none")))
      WAT
    prepare(instance, "sub").call { |slots| slots[0] = 10_u64; slots[1] = 3_u64 }.should eq 7
    prepare(instance, "high").call { |slots| slots[0] = 1_u64; slots[1] = 2_u64; slots[2] = 3_u64 }.should eq 2
    prepare(instance, "none").call { }.should eq 0
  end

  it "works in all tiers, and while the function is optimized" do
    source = %[(module (func (export "sum") (param i32) (result i32) (local i32)
      (loop (local.set 1 (i32.add (local.get 1) (local.get 0))) (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1))))) (local.get 1)))]
    Awsm::JIT::Tier.values.each do |tier|
      sum = prepare(instantiate(source, tier: tier), "sum")
      3000.times { (sum.call { |slots| slots[0] = 1000_u64 } & UInt32::MAX).should eq 500_500 }
    end
  end

  it "does not allocate memory" do
    increment = prepare(instantiate(%[(module (func (export "f") (param i32) (result i32) (i32.add (local.get 0) (i32.const 1))))]), "f")
    increment.call { |slots| slots[0] = 1_u64 }
    before = GC.stats.total_bytes
    1000.times { increment.call { |slots| slots[0] = 1_u64 } }
    (GC.stats.total_bytes - before).should be < 20_000
  end

  it "can be used again after a trap, and during a call" do
    linker = R::Linker.new
    nested = nil.as(R::PreparedCall?)
    linker.define("h", "f", ->(n : Int32) { n == 0 ? 0 : (nested.not_nil!.call { |slots| slots[0] = (n - 1).to_u64 } & UInt32::MAX).to_i32 + 1 })
    instance = instantiate(<<-WAT, linker: linker)
      (module (import "h" "f" (func $h (param i32) (result i32)))
        (func (export "f") (param i32) (result i32)
          (if (i32.eq (local.get 0) (i32.const 99)) (then unreachable)) (call $h (local.get 0))))
      WAT
    call = nested = prepare(instance, "f")
    2.times do
      (call.call { |slots| slots[0] = 20_u64 } & UInt32::MAX).should eq 20
      expect_trap("unreachable") { call.call { |slots| slots[0] = 99_u64 } }
    end
  end

  it "limits instructions of each call" do
    call = prepare(instantiate(%[(module (func (export "f") (param i32) (loop (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1)))))))], R::ExecutionLimits.new(max_instructions: 100_000_u64)), "f")
    200.times { call.call { |slots| slots[0] = 1000_u64 } }
    expect_raises(R::GasExhausted) { call.call { |slots| slots[0] = 1_000_000_u64 } }
    call.call { |slots| slots[0] = 1000_u64 }
  end

  it "refuses references" do
    instance = instantiate(%[(module (func (export "f") (param externref)))])
    expect_raises(Awsm::Error::TypeMismatch) { prepare(instance, "f") }
  end
end

describe R::Function do
  describe ".prepared" do
    source = <<-WAT
      (module
        (import "h" "f" (func $f (param i32 i64 v128 f32) (result f64)))
        (func (export "f") (param i32) (result f64)
          (call $f (local.get 0) (i64.const -2) (v128.const i64x2 3 4) (f32.const 0.5))))
      WAT
    type = Awsm::Types::FuncType.new(
      [Awsm::Types::ValueType::I32, Awsm::Types::ValueType::I64, Awsm::Types::ValueType::V128, Awsm::Types::ValueType::F32],
      [Awsm::Types::ValueType::F64])

    it "passes bits, without allocating memory" do
      store = R::Store.new
      linker = R::Linker.new
      linker.define("h", "f", R::Function.prepared(store, type) do |slots|
        sum = slots[0].to_u32!.to_i32! + slots[1].to_i64! + slots[2] + slots[3] + slots[4].to_u32!.unsafe_as(Float32)
        slots[0] = sum.to_f64.unsafe_as(UInt64)
      end)
      call = prepare(instantiate(source, linker: linker, store: store), "f")
      sum = 0.0
      allocated = Array.new(5) do
        before = GC.stats.total_bytes
        1000.times { sum = call.call { |slots| slots[0] = 10_u64 }.unsafe_as(Float64) }
        GC.stats.total_bytes - before
      end
      sum.should eq 15.5
      allocated.min.should be < 1000
    end

    it "passes on what the block raises" do
      store = R::Store.new
      linker = R::Linker.new
      linker.define("h", "f", R::Function.prepared(store, type) { raise "no" })
      expect_raises(Exception, "no") { prepare(instantiate(source, linker: linker, store: store), "f").call { } }
    end

    it "refuses references" do
      references = Awsm::Types::FuncType.new([Awsm::Types::ValueType::FuncRef], [] of Awsm::Types::ValueType)
      expect_raises(Awsm::Error::TypeMismatch) { R::Function.prepared(R::Store.new, references) { } }
    end
  end
end
