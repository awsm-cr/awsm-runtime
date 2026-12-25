require "./spec_helper"

# The code for a division depends on the divisor if that is a constant.
private NARROW = [1_u32, 2_u32, 3_u32, 5_u32, 6_u32, 7_u32, 9_u32, 10_u32, 11_u32, 12_u32, 14_u32, 17_u32, 25_u32, 28_u32, 60_u32, 64_u32, 100_u32,
                  125_u32, 625_u32, 641_u32, 1000_u32, 1024_u32, 3600_u32, 10000_u32, 65535_u32, 65536_u32, 65537_u32, 1_000_000_u32, 1_000_003_u32,
                  0x3FFF_FFFF_u32, 0x7FFF_FFFE_u32, 0x7FFF_FFFF_u32, 0x8000_0000_u32, 0x8000_0001_u32, 0xAAAA_AAAB_u32, 0xFFFF_FF9C_u32,
                  0xFFFF_FFF6_u32, 0xFFFF_FFF9_u32, 0xFFFF_FFFC_u32, 0xFFFF_FFFD_u32, 0xFFFF_FFFE_u32, 0xFFFF_FFFF_u32]
private WIDE = NARROW.map(&.to_u64) + NARROW.map { |n| n.to_i32!.to_i64.to_u64! } + NARROW.map { |n| n.to_u64 << 31 | 1 } +
               [1_u64 << 32, 1_u64 << 63, (1_u64 << 63) - 1, (1_u64 << 63) + 1, 10_000_000_000_u64, 1_000_000_007_u64 * 998_244_353, 0xAAAA_AAAA_AAAA_AAAB_u64]

private KINDS = %w[div_s div_u rem_s rem_u]

# Numbers around multiples of *divisor* and at the ends of the range.
private def numerators(divisor : T, random : Random) : Array(T) forall T
  bases = [T.zero, divisor, T::MAX // divisor &* divisor, (T::MAX // divisor // 2) &* divisor, T::MAX // 2, T::MAX, random.rand(T::MIN..T::MAX)]
  bases.flat_map { |base| [base &- 1, base, base &+ 1] }
end

private def expected(kind : String, a : T, b : T, signed : S.class) forall T, S
  case kind
  when "div_u" then a // b
  when "rem_u" then a % b
  when "div_s" then a.unsafe_as(S).tdiv(b.unsafe_as(S)).unsafe_as(T)
  else              a.unsafe_as(S).remainder(b.unsafe_as(S)).unsafe_as(T)
  end
end

private def check(type : String, divisors : Array(T), signed : S.class, tier, & : T -> Awsm::Value) forall T, S
  random = Random.new(7)
  divisors.uniq!.each_slice(40) do |some|
    functions = some.flat_map do |divisor|
      KINDS.map { |kind| %[(func (export "#{kind} #{divisor}") (param #{type}) (result #{type}) (#{type}.#{kind} (local.get 0) (#{type}.const #{divisor})))] }
    end
    mod = Awsm::Text::Parser.parse("(module #{functions.join('\n')})")
    instance = Awsm::Runtime::ModuleInstance.new(Awsm::Runtime::Store.new, Awsm::Runtime::CompiledModule.new(mod, tier))
    some.each do |divisor|
      numerators(divisor, random).each do |number|
        KINDS.each do |kind|
          # These trap or are not defined in Crystal.
          next if kind.ends_with?("_s") && divisor == T::MAX
          found = instance.call("#{kind} #{divisor}", [yield number])
          found.should eq([yield expected(kind, number, divisor, signed)]), "#{type}.#{kind} of #{number} and #{divisor}"
        end
      end
    end
  end
end

describe "Division by constants" do
  {Awsm::JIT::Tier::Baseline, Awsm::JIT::Tier::Optimized}.each do |tier|
    it "is exact for 32-bit numbers in #{tier} code" do
      check("i32", NARROW, Int32, tier) { |number| Awsm::Value.i32(number.to_i32!) }
    end

    it "is exact for 64-bit numbers in #{tier} code" do
      check("i64", WIDE, Int64, tier) { |number| Awsm::Value.i64(number.to_i64!) }
    end

    it "traps as if the divisor were not known in #{tier} code" do
      mod = Awsm::Text::Parser.parse(<<-WAT)
        (module (func (export "zero") (param i32) (result i32) (i32.div_u (local.get 0) (i32.const 0)))
          (func (export "overflow") (param i64) (result i64) (i64.div_s (local.get 0) (i64.const -1)))
          (func (export "remainder") (param i64) (result i64) (i64.rem_s (local.get 0) (i64.const -1))))
        WAT
      instance = Awsm::Runtime::ModuleInstance.new(Awsm::Runtime::Store.new, Awsm::Runtime::CompiledModule.new(mod, tier))
      expect_raises(Awsm::Error::Trap, "integer divide by zero") { instance.call("zero", [Awsm::Value.i32(1)]) }
      expect_raises(Awsm::Error::Trap, "integer overflow") { instance.call("overflow", [Awsm::Value.i64(Int64::MIN)]) }
      instance.call("remainder", [Awsm::Value.i64(Int64::MIN)]).should eq [Awsm::Value.i64(0_i64)]
    end
  end
end
