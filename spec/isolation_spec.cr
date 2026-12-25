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
    end
  end
end
