require "./spec_helper"

private SPIN = %[(module (func (export "f") (loop (br 0))))]

describe R::ExecutionLimits do
  TIERS.each do |tier|
    describe tier do
      it "stops loops" do
        expect_raises(R::GasExhausted, "instruction limit exceeded") do
          instantiate(SPIN, R::ExecutionLimits.new(max_instructions: 1000_u64), tier: tier).call("f")
        end
      end

      it "allows exactly as many instructions as given, for each call" do
        wat = %[(module (func (export "f") nop nop nop))]
        exact = instantiate(wat, R::ExecutionLimits.new(max_instructions: 4_u64), tier: tier)
        3.times { exact.call("f") }
        short = instantiate(wat, R::ExecutionLimits.new(max_instructions: 3_u64), tier: tier)
        expect_raises(R::GasExhausted) { short.call("f") }
      end

      it "counts calls made by host functions" do
        linker = R::Linker.new
        instance = nil.as(R::ModuleInstance?)
        linker.define("h", "r", -> { instance.not_nil!.call("g"); nil })
        instance = instantiate(<<-WAT, R::ExecutionLimits.new(max_instructions: 1000_u64), linker: linker, tier: tier)
          (module (import "h" "r" (func $r))
            (func (export "g") (local i32) (local.set 0 (i32.const 30))
              (loop (br_if 0 (local.tee 0 (i32.sub (local.get 0) (i32.const 1))))))
            (func (export "f") (loop (call $r) (br 0))))
          WAT
        instance.not_nil!.call("g")
        expect_raises(R::GasExhausted) { instance.not_nil!.call("f") }
      end
    end
  end

  it "bounds memories and tables" do
    limits = R::ExecutionLimits.new(max_memory_pages: 2_u64, max_table_elements: 5_u64)
    instance = instantiate(<<-WAT, limits)
      (module (memory 1) (table 1 funcref)
        (func (export "memory") (param i32) (result i32) (memory.grow (local.get 0)))
        (func (export "table") (param i32) (result i32) (table.grow (ref.null func) (local.get 0))))
      WAT
    instance.call("memory", [V.i32(2)]).should eq [V.i32(-1)]
    instance.call("memory", [V.i32(1)]).should eq [V.i32(1)]
    instance.call("table", [V.i32(5)]).should eq [V.i32(-1)]
    instance.call("table", [V.i32(4)]).should eq [V.i32(1)]
    expect_raises(Awsm::Error::RuntimeError, "exceeds the limit") { instantiate("(module (memory 3))", limits) }
    expect_raises(Awsm::Error::RuntimeError, "exceeds the limit") { instantiate("(module (table 6 funcref))", limits) }
  end

  it "is unlimited by default and strict on request" do
    R::ExecutionLimits.default.max_instructions.should be_nil
    expect_raises(R::GasExhausted) { instantiate(SPIN, R::ExecutionLimits.strict).call("f") }
  end
end
