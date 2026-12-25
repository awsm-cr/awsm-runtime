require "./spec_helper"

# The script of the official testsuite for these instructions calls none of them.
private SOURCE = <<-WAT
  (module
    (func (export "f32x4_s") (param v128) (result v128) (i32x4.relaxed_trunc_f32x4_s (local.get 0)))
    (func (export "f32x4_u") (param v128) (result v128) (i32x4.relaxed_trunc_f32x4_u (local.get 0)))
    (func (export "f64x2_s_zero") (param v128) (result v128) (i32x4.relaxed_trunc_f64x2_s_zero (local.get 0)))
    (func (export "f64x2_u_zero") (param v128) (result v128) (i32x4.relaxed_trunc_f64x2_u_zero (local.get 0))))
  WAT

private def f32x4(a : Float32, b : Float32, c : Float32, d : Float32) : V
  words = {a, b, c, d}.map(&.unsafe_as(UInt32).to_u64)
  V.v128(R::V128.new(words[0] | words[1] << 32, words[2] | words[3] << 32))
end

private def f64x2(a : Float64, b : Float64) : V
  V.v128(R::V128.new(a.unsafe_as(UInt64), b.unsafe_as(UInt64)))
end

private def lanes(instance, name, argument) : Array(UInt32)
  vector = instance.call(name, [argument])[0].as_v128
  Array.new(4) { |i| vector.u32(i) }
end

describe "Relaxed truncation" do
  TIERS.each do |tier|
    describe "with #{tier} code" do
      it "rounds numbers that fit towards zero" do
        instance = instantiate(SOURCE, tier: tier)
        lanes(instance, "f32x4_s", f32x4(1.9_f32, -1.9_f32, -2147483648_f32, 2147483520_f32)).should eq [1, UInt32::MAX, 0x80000000_u32, 0x7fffff80]
        lanes(instance, "f32x4_u", f32x4(1.9_f32, 0.5_f32, 2147483648_f32, 4294967040_f32)).should eq [1, 0, 0x80000000_u32, 0xffffff00_u32]
        lanes(instance, "f64x2_s_zero", f64x2(-1.9, 2147483647.9)).should eq [UInt32::MAX, 0x7fffffff, 0, 0]
        lanes(instance, "f64x2_s_zero", f64x2(-2147483648.9, 0.9)).should eq [0x80000000_u32, 0, 0, 0]
        lanes(instance, "f64x2_u_zero", f64x2(4294967295.9, 2147483648.5)).should eq [UInt32::MAX, 0x80000000_u32, 0, 0]
      end

      it "gives one of the results the specification allows for others" do
        instance = instantiate(SOURCE, tier: tier)
        minimum = 0x80000000_u32
        signed = { {Float64::NAN, 0_u32}, {3e9, 0x7fffffff_u32}, {-3e9, minimum}, {Float64::INFINITY, 0x7fffffff_u32} }
        unsigned = { {Float64::NAN, 0_u32}, {5e9, UInt32::MAX}, {-1.0, 0_u32}, {-Float64::INFINITY, 0_u32} }
        signed.each do |number, saturated|
          {lanes(instance, "f32x4_s", f32x4(number.to_f32!, 1, 2, 3))[0], lanes(instance, "f64x2_s_zero", f64x2(number, 1))[0]}
            .each { |result| [saturated, minimum].should contain(result) }
        end
        unsigned.each do |number, saturated|
          {lanes(instance, "f32x4_u", f32x4(number.to_f32!, 1, 2, 3))[0], lanes(instance, "f64x2_u_zero", f64x2(number, 1))[0]}
            .each { |result| [saturated, UInt32::MAX].should contain(result) }
        end
      end
    end
  end
end
