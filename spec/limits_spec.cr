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

      it "stops when the store is interrupted, and stays stopped" do
        store = R::Store.new
        instance = instantiate(%[(module (func (export "f") (loop (br 0))) (func (export "g")))], store: store, tier: tier)
        other = instantiate(SPIN, R::ExecutionLimits.new(max_instructions: 1000_u64), tier: tier)
        instance.call("g")
        spawn { store.interrupt }
        expect_raises(R::Interrupted, "interrupted") { instance.call("f") }
        store.interrupted?.should be_true
        expect_raises(R::Interrupted) { instance.call("g") }
        expect_raises(R::GasExhausted) { other.call("f") }
      end

      it "cannot be kept from stopping by catching exceptions" do
        store = R::Store.new
        instance = instantiate(<<-WAT, store: store, tier: tier)
          (module (func $spin (loop (br 0)))
            (func (export "f") (loop $again (block $caught (try_table (catch_all $caught) (call $spin))) (br $again))))
          WAT
        spawn { store.interrupt }
        expect_raises(R::Interrupted) { instance.call("f") }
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

  it "bounds arrays" do
    instance = instantiate(<<-WAT, R::ExecutionLimits.new(max_array_size: 100_u64))
      (module (type $a (array i32)) (func (export "new") (param i32) (drop (array.new_default $a (local.get 0)))))
      WAT
    instance.call("new", [V.i32(25)])
    expect_trap("allocation size too large") { instance.call("new", [V.i32(26)]) }
    R::ExecutionLimits.new(max_array_size: UInt64::MAX).max_array_size.should eq 1 << 30
  end

  describe "for the memory of objects" do
    limits = R::ExecutionLimits.new(max_object_memory: 8_u64 << 20)
    exhausted = "out of garbage collected memory"

    it "stops guests that keep everything" do
      instance = instantiate(<<-WAT, limits)
        (module
          (type $node (struct (field (ref null $node)) (field i64)))
          (type $bytes (array i8))
          (tag $e (param i64))
          (table $exceptions 1000000 exnref)
          (table $arrays 1000 (ref null $bytes))
          (func (export "list") (local $list (ref null $node))
            (loop (local.set $list (struct.new $node (local.get $list) (i64.const 1))) (br 0)))
          (func (export "arrays") (local $i i32)
            (loop
              (table.set $arrays (local.get $i) (array.new_default $bytes (i32.const 100000)))
              (local.set $i (i32.add (local.get $i) (i32.const 1)))
              (br 0)))
          (func (export "exceptions") (local $i i32)
            (loop $l
              (table.set $exceptions (local.get $i)
                (block $h (result exnref) (try_table (catch_all_ref $h) (throw $e (i64.const 1))) (unreachable)))
              (local.set $i (i32.add (local.get $i) (i32.const 1)))
              (br $l))))
        WAT
      {"list", "arrays", "exceptions"}.each { |name| expect_trap(exhausted) { instance.call(name) } }
    end

    it "does not stop guests that let go" do
      instance = instantiate(<<-WAT, limits)
        (module (type $bytes (array i8)) (type $s (struct (field i64)))
          (func (export "f") (local $i i32)
            (loop
              (drop (array.new_default $bytes (i32.const 100000)))
              (drop (struct.new $s (i64.const 1)))
              (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 2000))))))
        WAT
      instance.call("f").should be_empty
    end

    it "is shared by the instances of a store, and no others" do
      wat = <<-WAT
        (module (type $bytes (array i8)) (table 100 (ref null $bytes))
          (func (export "keep") (param i32) (table.set (local.get 0) (array.new_default $bytes (i32.const 1000000)))))
        WAT
      store = R::Store.new
      first, second = instantiate(wat, limits, store), instantiate(wat, limits, store)
      5.times { |i| first.call("keep", [V.i32(i)]) }
      other = instantiate(wat, limits)
      5.times { |i| other.call("keep", [V.i32(i)]) }
      expect_trap(exhausted) { 5.times { |i| second.call("keep", [V.i32(i)]) } }
    end

    it "includes exceptions of the host" do
      store, linker = R::Store.new, R::Linker.new
      tag = R::Tag.new(store, Awsm::Types::FuncType.new([Awsm::Types::ValueType::I64], [] of Awsm::Types::ValueType))
      linker.define("h", "e", tag)
      linker.define_host_function("h", "throw", NOTHING) { raise R::WasmException.new(tag, [V.i64(1)]) }
      instance = instantiate(<<-WAT, R::ExecutionLimits.new(max_object_memory: 1_u64 << 20), store, linker)
        (module (import "h" "throw" (func $throw)) (table 1000000 exnref)
          (func (export "f") (local $i i32)
            (loop $l
              (table.set (local.get $i) (block $h (result exnref) (try_table (catch_all_ref $h) (call $throw)) (unreachable)))
              (local.set $i (i32.add (local.get $i) (i32.const 1)))
              (br $l))))
        WAT
      expect_trap(exhausted) { instance.call("f") }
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

describe Awsm::Runtime::Store do
  it "counts memories and tables together with those of its siblings" do
    mod = Awsm::Text::Parser.parse("(module (memory 1))")
    limits = Awsm::Runtime::ExecutionLimits.new(max_total_memory: 2_u64 * 65_536)
    store = Awsm::Runtime::Store.new
    kept = [store, store.sibling].map { |owner| Awsm::Runtime::ModuleInstance.new(owner, mod, limits: limits) }
    expect_raises(Awsm::Error::RuntimeError, "exceed the limit") do
      Awsm::Runtime::ModuleInstance.new(store.sibling, mod, limits: limits)
    end
    kept.size.should eq 2
    Awsm::Runtime::ModuleInstance.new(Awsm::Runtime::Store.new, mod, limits: limits)
  end

  it "is not interrupted together with its siblings" do
    store = Awsm::Runtime::Store.new
    store.sibling.interrupt
    store.interrupted?.should be_false
  end
end
