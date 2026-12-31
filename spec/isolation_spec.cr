require "./spec_helper"

# Ways out of the sandbox that were found by review or fuzzing.
describe "Isolation" do
  TIERS.each do |tier|
    context "with #{tier} code" do
      # What earlier calls left on the stack must not become the initial value of
      # a local, which would let a guest forge references.
      it "initializes locals that a handler reads after a throw in the first block" do
        instance = instantiate(<<-WAT, tier: tier)
          (module
            (type $box (struct (field (mut i64))))
            (tag $t)
            (func $throw (throw $t))
            (func $dirty (param i64 i64 i64 i64 i64 i64) (result i64) (local.get 5))
            (func $number (result i64) (local $x i64)
              (block $h (try_table (catch_all $h) (call $throw) (local.set $x (i64.const 1))))
              (local.get $x))
            (func $reference (result i64) (local $x (ref null $box))
              (block $h (try_table (catch_all $h) (call $throw) (local.set $x (struct.new $box (i64.const 1)))))
              (struct.get $box 0 (local.get $x)))
            (func (export "number") (result i64)
              (drop (call $dirty #{"(i64.const 0x4140)" * 6}))
              (call $number))
            (func (export "reference") (result i64)
              (drop (call $dirty #{"(i64.const 0x4140)" * 6}))
              (call $reference)))
          WAT
        instance.call("number").should eq [V.i64(0)]
        expect_trap("null structure reference") { instance.call("reference") }
      end

      # Operations on ranges must not do more work than the instruction limit
      # allows. Each of these would otherwise take a hundred rounds.
      {
        "memory.fill"       => "(memory.fill (i32.const 0) (i32.const 1) (i32.const 65536))",
        "memory.copy"       => "(memory.copy (i32.const 0) (i32.const 1) (i32.const 65535))",
        "memory.init"       => "(memory.init $bytes (i32.const 0) (i32.const 0) (i32.const 6400))",
        "table.fill"        => "(table.fill $table (i32.const 0) (ref.null func) (i32.const 1000))",
        "table.copy"        => "(table.copy $table $table (i32.const 0) (i32.const 1) (i32.const 999))",
        "table.init"        => "(table.init $table $functions (i32.const 0) (i32.const 0) (i32.const 800))",
        "table.grow"        => "(drop (table.grow $grown (ref.null func) (i32.const 1000)))",
        "array.new"         => "(drop (array.new $array (i64.const 1) (i32.const 1000)))",
        "array.new_default" => "(drop (array.new_default $array (i32.const 1000)))",
        "array.new_data"    => "(drop (array.new_data $array $bytes (i32.const 0) (i32.const 800)))",
        "array.new_elem"    => "(drop (array.new_elem $references $functions (i32.const 0) (i32.const 800)))",
        "array.fill"        => "(array.fill $array (global.get $numbers) (i32.const 0) (i64.const 1) (i32.const 1000))",
        "array.copy"        => "(array.copy $array $array (global.get $numbers) (i32.const 0) (global.get $numbers) (i32.const 0) (i32.const 1000))",
        "array.init_data"   => "(array.init_data $array $bytes (global.get $numbers) (i32.const 0) (i32.const 0) (i32.const 800))",
        "array.init_elem"   => "(array.init_elem $references $functions (global.get $pointers) (i32.const 0) (i32.const 0) (i32.const 800))",
        "struct.new"        => "(drop (struct.new_default $large))",
      }.each do |name, code|
        it "charges #{name} for its size" do
          instance = instantiate(<<-WAT, R::ExecutionLimits.new(max_instructions: 5000_u64), tier: tier)
            (module
              (type $array (array (mut i64)))
              (type $references (array (mut funcref)))
              (type $large (struct #{"(field (mut i64))" * 1000}))
              (memory 1)
              (table $table 1000 funcref)
              (table $grown 0 funcref)
              (data $bytes "#{"0123456789abcdef" * 400}")
              (elem $functions funcref #{"(ref.null func)" * 800})
              (global $numbers (ref $array) (array.new_default $array (i32.const 1000)))
              (global $pointers (ref $references) (array.new_default $references (i32.const 1000)))
              (global $rounds (mut i32) (i32.const 0))
              (func (export "rounds") (result i32) (global.get $rounds))
              (func (export "f")
                (loop $again
                  #{code}
                  (global.set $rounds (i32.add (global.get $rounds) (i32.const 1)))
                  (br_if $again (i32.lt_u (global.get $rounds) (i32.const 100))))))
            WAT
          expect_raises(R::GasExhausted) { instance.call("f") }
          instance.call("rounds")[0].as_i32.should be > 0
        end
      end

      it "reports what is wrong with an operation that is out of bounds rather than its cost" do
        instance = instantiate(<<-WAT, R::ExecutionLimits.new(max_instructions: 100_u64), tier: tier)
          (module (memory 1) (func (export "f") (memory.fill (i32.const 0) (i32.const 0) (i32.const -1))))
          WAT
        expect_trap("out of bounds memory access") { instance.call("f") }
      end

      it "charges for the frames that an exception passes" do
        wat = <<-WAT
          (module (tag $t)
            (func $deep (param i32)
              (if (i32.eqz (local.get 0)) (then (throw $t)))
              (call $deep (i32.sub (local.get 0) (i32.const 1))))
            (func (export "f")
              (block $h (try_table (catch_all $h) (call $deep (i32.const 1000)))) nop))
          WAT
        # Getting there takes about 8000 instructions, and unwinding 1000.
        instantiate(wat, R::ExecutionLimits.new(max_instructions: 9_500_u64), tier: tier).call("f")
        expect_raises(R::GasExhausted) { instantiate(wat, R::ExecutionLimits.new(max_instructions: 8_500_u64), tier: tier).call("f") }
      end
    end
  end

  it "refuses functions whose code would be far larger than they are" do
    params = "i64 " * 1000
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(<<-WAT))
      (module
        (func (export "small"))
        (func $many (param #{params}) (result #{params}) (unreachable))
        (func (export "f")
          (call $many #{"(i64.const 0)" * 1000}) #{"(call $many)" * 2000}
          (unreachable)))
      WAT
    # That is no reason not to compile the others.
    compiled.precompile
    instance = R::ModuleInstance.new(R::Store.new, compiled)
    instance.call("small")
    expect_raises(Awsm::JIT::CompilationError, "too large") { instance.call("f") }
  end

  # Conditional branches of AArch64 reach 1 MiB, and this table is larger.
  it "compiles branches over a large amount of code" do
    instance = instantiate(<<-WAT)
      (module (func (export "f") (param i32) (result i32)
        (block $far
          (br_if $far (local.get 0))
          (block $near (br_table #{"$near " * 300_000} (local.get 0)))
          (return (i32.const 1)))
        (i32.const 2)))
      WAT
    instance.call("f", [V.i32(0)]).should eq [V.i32(1)]
    instance.call("f", [V.i32(1)]).should eq [V.i32(2)]
  end

  it "bounds all memories and tables of a store together" do
    limits = R::ExecutionLimits.new(max_total_memory: 256_u64 << 10)
    store = R::Store.new
    memory = instantiate(%[(module (memory (export "m") 2) (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0))))], limits, store: store)
    filler = instantiate(%[(module (table 8192 funcref) (func (export "f")))], limits, store: store)
    memory.call("grow", [V.i32(2)]).should eq [V.i32(-1)]
    memory.call("grow", [V.i32(1)]).should eq [V.i32(2)]
    expect_raises(Awsm::Error::RuntimeError, "limit of 262144 bytes") { instantiate("(module (memory 1))", limits, store: store) }
    table = %[(module (table 0 funcref) (func (export "grow") (result i32) (table.grow (ref.null func) (i32.const 1))))]
    instantiate(table, limits, store: store).call("grow").should eq [V.i32(-1)]
    instantiate("(module (memory 1))", limits)
    # Keeps the instances from being freed until here.
    {memory, filler}.size.should eq 2
  end
end
