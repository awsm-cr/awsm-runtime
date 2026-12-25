require "./spec_helper"

private alias T = Awsm::Types

private def shared_everything(source : String, tier = Awsm::JIT::Tier::Automatic, store = R::Store.new, linker = R::Linker.new, limits = R::ExecutionLimits.default) : R::ModuleInstance
  R::ModuleInstance.new(store, R::CompiledModule.new(Awsm::Text::Parser.parse("(module #{source})"), tier, shared_everything: true), linker, limits)
end

private SHARED_ANY = T::ValueType.ref(T::AbstractHeapType::Any, sharedness: :shared)
private SHARED_EQ  = T::ValueType.ref(T::AbstractHeapType::Eq, sharedness: :shared)

# How each kind of place is declared, set, and accessed, by the type it has.
private PLACES = {
  "global" => {"(global $g SHARED (mut TYPE) (ZERO))", "$g", ""},
  "struct" => {"(type $s SHARED (struct (field i8) (field (mut TYPE)) (field i64)) END) (global $o (ref $s) (struct.new_default $s))", "$s 1", "(global.get $o)"},
  "array"  => {"(type $a SHARED (array (mut TYPE)) END) (global $o (ref $a) (array.new_default $a (i32.const 9)))", "$a", "(global.get $o) (i32.const 7)"},
}

private def declare(place : String, type : String, shared : Bool) : String
  declaration = PLACES[place][0].gsub("TYPE", type).gsub("ZERO", "#{type}.const 0")
  return declaration.gsub("SHARED", "").gsub("END", "") unless shared
  place == "global" ? declaration.gsub("SHARED (mut #{type})", "(shared mut #{type})") : declaration.gsub("SHARED", "(shared").gsub("END", ")")
end

private OPERATIONS = {
  "add"  => ->(old : UInt64, operand : UInt64) { old &+ operand },
  "sub"  => ->(old : UInt64, operand : UInt64) { old &- operand },
  "and"  => ->(old : UInt64, operand : UInt64) { old & operand },
  "or"   => ->(old : UInt64, operand : UInt64) { old | operand },
  "xor"  => ->(old : UInt64, operand : UInt64) { old ^ operand },
  "xchg" => ->(_old : UInt64, operand : UInt64) { operand },
}

private NUMBERS = {0_u64, 1_u64, 0x7fffffff_u64, 0x80000000_u64, 0xffffffff_u64, 0x0123456789abcdef_u64, UInt64::MAX}

describe "Shared everything" do
  it "has to be asked for" do
    source = "(module (type (shared (func))))"
    expect_raises(Awsm::Error::ValidationError, "shared-everything-threads") { instantiate(source) }
    shared_everything("(type (shared (func)))").exports.should be_empty
  end

  TIERS.each do |tier|
    describe "with #{tier} code" do
      {"i32", "i64"}.each do |type|
        PLACES.each do |place, (_, immediates, operands)|
          it "changes #{type}s in a #{place} atomically" do
            mask = type == "i32" ? UInt32::MAX.to_u64 : UInt64::MAX
            {true, false}.each do |shared|
              next if place == "global" && !shared && tier.baseline?
              code = OPERATIONS.keys.join('\n') do |operation|
                %[(func (export "#{operation}") (param #{type}) (result #{type}) (#{place}.atomic.rmw.#{operation} #{operation.size.odd? ? "seqcst" : "acqrel"} #{immediates} #{operands} (local.get 0)))]
              end
              instance = shared_everything(<<-WAT, tier)
                #{declare(place, type, shared)} #{code}
                (func (export "get") (result #{type}) (#{place}.atomic.get seqcst #{immediates} #{operands}))
                (func (export "set") (param #{type}) (#{place}.atomic.set acqrel #{immediates} #{operands} (local.get 0)))
                (func (export "plain") (result #{type}) (#{place}.get #{immediates} #{operands}))
                (func (export "cmpxchg") (param #{type} #{type}) (result #{type})
                  (#{place}.atomic.rmw.cmpxchg seqcst #{immediates} #{operands} (local.get 0) (local.get 1)))
                WAT
              value = ->(number : UInt64) { type == "i32" ? V.i32(number.to_i32!) : V.i64(number.to_i64!) }
              current = 0_u64
              NUMBERS.each do |number|
                OPERATIONS.each do |name, operation|
                  instance.call(name, [value.call(number)]).should eq [value.call(current)]
                  current = operation.call(current, number) & mask
                  instance.call("get").should eq [value.call(current)]
                  instance.call("plain").should eq [value.call(current)]
                end
                instance.call("cmpxchg", [value.call(current &+ 1), value.call(1_u64)]).should eq [value.call(current)]
                instance.call("get").should eq [value.call(current)]
                instance.call("cmpxchg", [value.call(current), value.call(number)]).should eq [value.call(current)]
                instance.call("get").should eq [value.call(number)]
                instance.call("set", [value.call(~number)])
                current = ~number & mask
                instance.call("get").should eq [value.call(current)]
              end
            end
          end
        end
      end

      it "extends small fields and elements" do
        instance = shared_everything(<<-WAT, tier)
          (type $s (shared (struct (field (mut i8)) (field (mut i8)) (field (mut i16)))))
          (type $a (shared (array (mut i16))))
          (func (export "f") (param i32) (result i32 i32 i32 i32 i32 i32 i32) (local $s (ref $s)) (local $a (ref $a))
            (local.set $s (struct.new_default $s)) (local.set $a (array.new_default $a (i32.const 3)))
            (struct.atomic.set seqcst $s 1 (local.get $s) (local.get 0))
            (struct.atomic.set seqcst $s 2 (local.get $s) (local.get 0))
            (array.atomic.set acqrel $a (local.get $a) (i32.const 1) (local.get 0))
            (struct.atomic.get_s seqcst $s 1 (local.get $s)) (struct.atomic.get_u acqrel $s 1 (local.get $s))
            (struct.atomic.get_s seqcst $s 2 (local.get $s))
            (array.atomic.get_s seqcst $a (local.get $a) (i32.const 1)) (array.atomic.get_u seqcst $a (local.get $a) (i32.const 1))
            (struct.get_u $s 0 (local.get $s))
            (i32.add (array.get_u $a (local.get $a) (i32.const 0)) (array.get_u $a (local.get $a) (i32.const 2))))
          WAT
        instance.call("f", [V.i32(-2)]).map(&.as_i32).should eq [-2, 254, -2, -2, 65534, 0, 0]
      end

      it "compares and exchanges references" do
        instance = shared_everything(<<-WAT, tier)
          (type $s (shared (struct (field i32))))
          (type $l (shared (struct (field (mut (ref null (shared eq)))))))
          (table $t shared 3 (ref null (shared eq)))
          (global $a (shared (ref $s)) (struct.new $s (i32.const 1)))
          (global $b (shared (ref $s)) (struct.new $s (i32.const 1)))
          (global $g (shared mut (ref null (shared eq))) (ref.null (shared eq)))
          (func (export "f") (result i32 i32 i32 i32 i32 i32) (local $l (ref $l))
            (ref.is_null (table.atomic.rmw.cmpxchg seqcst $t (i32.const 2) (ref.null (shared eq)) (global.get $a)))
            (ref.eq (table.atomic.rmw.cmpxchg seqcst $t (i32.const 2) (global.get $b) (global.get $b)) (global.get $a))
            (ref.eq (table.atomic.rmw.xchg acqrel $t (i32.const 2) (global.get $b)) (global.get $a))
            (ref.eq (table.atomic.get acqrel $t (i32.const 2)) (global.get $b))
            (table.atomic.set acqrel $t (i32.const 2) (ref.i31_shared (i32.const 5)))
            (i31.get_s (ref.cast (ref (shared i31)) (table.get $t (i32.const 2))))
            (local.set $l (struct.new $l (global.get $a)))
            (drop (struct.atomic.rmw.xchg seqcst $l 0 (local.get $l) (ref.i31_shared (i32.const 7))))
            (drop (struct.atomic.rmw.cmpxchg seqcst $l 0 (local.get $l) (ref.i31_shared (i32.const 7)) (global.get $b)))
            (global.atomic.set seqcst $g (struct.get $l 0 (local.get $l)))
            (ref.eq (global.atomic.get seqcst $g) (global.get $b)))
          WAT
        instance.call("f").map(&.as_i32).should eq [1, 1, 1, 1, 5, 1]
      end

      it "traps like other accesses" do
        instance = shared_everything(<<-WAT, tier)
          (type $s (shared (struct (field (mut i32))))) (type $a (shared (array (mut i64))))
          (table shared 2 (ref null (shared any)))
          (func (export "struct") (param i32) (result i32) (struct.atomic.rmw.add seqcst $s 0 (ref.null $s) (i32.const 1)))
          (func (export "array") (param i32) (result i32) (array.atomic.set seqcst $a (ref.null $a) (local.get 0) (i64.const 1)) (i32.const 0))
          (func (export "element") (param i32) (result i32) (i32.wrap_i64
            (array.atomic.rmw.xchg seqcst $a (array.new_default $a (i32.const 3)) (local.get 0) (i64.const 1))))
          (func (export "table") (param i32) (result i32) (ref.is_null (table.atomic.get seqcst (local.get 0))))
          WAT
        expect_trap("null structure reference") { instance.call("struct", [V.i32(0)]) }
        expect_trap("null array reference") { instance.call("array", [V.i32(0)]) }
        {3, -1}.each { |index| expect_trap("out of bounds array access") { instance.call("element", [V.i32(index)]) } }
        {2, -1}.each { |index| expect_trap("out of bounds table access") { instance.call("table", [V.i32(index)]) } }
        instance.call("element", [V.i32(2)]).should eq [V.i32(0)]
        instance.call("table", [V.i32(1)]).should eq [V.i32(1)]
      end

      it "copies, fills and initializes shared arrays and tables" do
        {"i8" => 1, "i16" => 2, "i32" => 4, "i64" => 8}.each do |type, size|
          signed = size < 4 ? "_u" : ""
          number = size == 8 ? "i64" : "i32"
          instance = shared_everything(<<-WAT, tier)
            (type $a (shared (array (mut #{type})))) (data $d shared "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ012345")
            (func (export "f") (param i32) (result #{number}) (local $a (ref $a))
              (local.set $a (array.new_data $a $d (i32.const 1) (i32.const 6)))
              (array.copy $a $a (local.get $a) (i32.const 1) (local.get $a) (i32.const 0) (i32.const 4))
              (array.copy $a $a (local.get $a) (i32.const 3) (local.get $a) (i32.const 4) (i32.const 2))
              (array.fill $a (local.get $a) (i32.const 5) (#{number}.const 77) (i32.const 1))
              (array.init_data $a $d (local.get $a) (i32.const 0) (i32.const 2) (i32.const 1))
              (array.get#{signed} $a (local.get $a) (local.get 0)))
            WAT
          data = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ012345".to_slice
          at = ->(offset : Int32) { size.times.sum { |i| data[offset + i].to_u64 << 8 * i } }
          original = Array.new(6) { |i| at.call(1 + i * size) }
          # The same steps on a list.
          list = original.dup
          list[1, 4] = original[0, 4]
          list[3, 2] = list[4, 2]
          list[5] = 77_u64
          list[0] = at.call(2)
          6.times { |i| instance.call("f", [V.i32(i)])[0].low_bits.should eq list[i] }
        end
        instance = shared_everything(<<-WAT, tier)
          (type $s (shared (struct (field i32)))) (type $a (shared (array (mut (ref null $s)))))
          (elem $e (shared (ref null $s)) (struct.new $s (i32.const 1)) (struct.new $s (i32.const 2)) (struct.new $s (i32.const 3)))
          (table $t shared 8 (ref null $s))
          (func (export "f") (result i32 i32 i32 i32) (local $a (ref $a))
            (table.init $t $e (i32.const 1) (i32.const 0) (i32.const 3))
            (table.copy $t $t (i32.const 2) (i32.const 1) (i32.const 3))
            (table.fill $t (i32.const 7) (table.get $t (i32.const 4)) (i32.const 1))
            (local.set $a (array.new_elem $a $e (i32.const 0) (i32.const 3)))
            (array.init_elem $a $e (local.get $a) (i32.const 0) (i32.const 1) (i32.const 1))
            (elem.drop $e)
            (struct.get $s 0 (table.get $t (i32.const 2))) (struct.get $s 0 (table.get $t (i32.const 7)))
            (struct.get $s 0 (array.get $a (local.get $a) (i32.const 0))) (struct.get $s 0 (array.get $a (local.get $a) (i32.const 2))))
          (func (export "dropped") (table.init $t $e (i32.const 0) (i32.const 0) (i32.const 1)))
          WAT
        instance.call("f").map(&.as_i32).should eq [1, 3, 2, 3]
        expect_trap("out of bounds table access") { instance.call("dropped") }
      end

      it "throws and catches exceptions in shared functions" do
        instance = shared_everything(<<-WAT, tier)
          (type $t (shared (func (param i32)))) (type $f (shared (func (param i32) (result i32)))) (tag $e (type $t))
          (global $x (shared mut (ref null (shared exn))) (ref.null (shared exn)))
          (func $throw (type $f) (throw $e (local.get 0)))
          (func (export "f") (type $f)
            (block $h (result i32 (ref (shared exn))) (try_table (catch_ref $e $h) (drop (call $throw (local.get 0)))) (unreachable))
            (global.set $x) (drop)
            (block $i (result i32) (try_table (catch $e $i) (throw_ref (global.get $x))) (unreachable)))
          WAT
        instance.call("f", [V.i32(42)]).should eq [V.i32(42)]
      end
    end
  end

  describe "for hosts" do
    it "has shared globals" do
      global = R::Global.new(T::GlobalType.new(T::ValueType::I64, true, shared: true), V.i64(5))
      global.shared?.should be_true
      R::Global.new(T::GlobalType.new(T::ValueType::I64, true), V.i64(5)).shared?.should be_false
      linker = R::Linker.new.define("h", "g", global)
      source = %[(import "h" "g" (global $g (shared mut i64))) (func (export "f") (drop (global.atomic.rmw.add seqcst $g (i64.const 3))))]
      {R::Store.new, R::Store.new}.each { |store| shared_everything(source, store: store, linker: linker).call("f") }
      global.value.should eq V.i64(11)
      expect_raises(Awsm::Error::ImportError, "incompatible") do
        shared_everything(%[(import "h" "g" (global $g (mut i64)))], linker: linker)
      end
    end

    it "has shared tables, which grow in place" do
      table = R::Table.new(T::TableType.new(T::Limits.new(2, 300_000), SHARED_ANY, shared: true), V.i31_ref(1))
      table.shared?.should be_true
      table.type.shared?.should be_true
      base = table.cell.value.base
      table.grow(3, V.i31_ref(2)).should eq 2
      table.grow(R::Table::RESERVED_ELEMENTS).should be_nil
      table.grow(R::Table::RESERVED_ELEMENTS - 5).should eq 5
      table.cell.value.base.should eq base
      {table[1], table[4], table[5]}.should eq({V.i31_ref(1), V.i31_ref(2), V.null(V::Kind::AnyRef)})
      # What does not fit the space that is reserved does if it is there from the start.
      R::Table.new(T::TableType.new(T::Limits.new(200_000), SHARED_ANY, shared: true)).size.should eq 200_000
      R::Table.new(T::TableType.new(T::Limits.new(2, 3), SHARED_ANY, shared: true)).grow(2).should be_nil
    end

    it "pays for the space that shared tables reserve, but does without if there is none" do
      source = %[(table (export "t") shared 1 (ref null (shared any)))]
      table = shared_everything(source, limits: R::ExecutionLimits.new(max_total_memory: 4096_u64)).exports["t"].as(R::Table)
      table.grow(1).should be_nil
      expect_raises(Awsm::Error::RuntimeError, "exceed the limit") do
        shared_everything("(table shared 1000 (ref null (shared any)))", limits: R::ExecutionLimits.new(max_total_memory: 4096_u64))
      end
    end

    it "does not take unshared references for shared ones" do
      instance = shared_everything(<<-WAT)
        (type $s (struct)) (type $t (shared (struct))) (type $f (shared (func)))
        (func (export "s") (result anyref) (struct.new $s))
        (func (export "e") (result externref) (extern.convert_any (struct.new $s)))
        (func (export "t") (result (ref $t)) (struct.new $t))
        (func (export "u") (result (ref null (shared extern))) (extern.convert_any (struct.new $t)))
        (func $f (export "f") (type $f)) (func $g (export "g"))
        (tag $x (export "x")) (tag $y (type $f))
        (func (export "ex") (result exnref) (block $h (result exnref) (try_table (catch_all_ref $h) (throw $x)) (unreachable)))
        (func (export "ey") (result (ref null (shared exn))) (block $h (result (ref null (shared exn))) (try_table (catch_ref $y $h) (throw $y)) (unreachable)))
        (func (export "any") (param (ref null (shared any))))
        (func (export "extern") (param (ref null (shared extern))))
        (func (export "func") (param (ref null (shared func))))
        (func (export "exn") (param (ref null (shared exn))))
        (func (export "unshared") (param anyref))
        WAT
      unshared, shared = { %w[s e ex], %w[t u ey] }.map { |names| names.map { |name| instance.call(name)[0] } }
      unshared << instance.exports["g"].as(R::Function).to_value
      shared << instance.exports["f"].as(R::Function).to_value
      {"any", "extern", "exn", "func"}.each_with_index do |name, i|
        expect_raises(Awsm::Error::TypeMismatch) { instance.call(name, [unshared[i]]) }
        instance.call(name, [shared[i]]).should be_empty
      end
      instance.call("any", [V.i31_ref(3)])
      instance.call("extern", [V.extern_ref(3)])
      expect_raises(Awsm::Error::TypeMismatch) { instance.call("unshared", [shared[0]]) }
    end

    it "has shared functions, which others cannot pass for" do
      store = R::Store.new
      type = T::FuncType.new([T::ValueType::I32], [T::ValueType::I32])
      linker = R::Linker.new
      linker.define_host_function("h", "shared", type, shared: true) { |_, args| [V.i32(args[0].as_i32 + 1)] }
      linker.define_host_function("h", "other", type) { |_, args| args }
      types = "(type $f (shared (func (param i32) (result i32))))"
      instance = shared_everything(%[#{types} (import "h" "shared" (func $h (type $f))) (func (export "f") (type $f) (call $h (local.get 0)))], store: store, linker: linker)
      instance.call("f", [V.i32(1)]).should eq [V.i32(2)]
      instance.exports["f"].as(R::Function).shared?.should be_true
      expect_raises(Awsm::Error::ImportError, "incompatible") do
        shared_everything(%[#{types} (import "h" "other" (func (type $f)))], store: store, linker: linker)
      end
      expect_raises(Awsm::Error::ValidationError, "must contain shared types only") do
        R::Function.new(store, T::FuncType.new([T::ValueType::AnyRef], [] of T::ValueType), shared: true) { [] of V }
      end
    end

    it "does not let shared functions throw what only one thread may see" do
      store = R::Store.new
      type = T::FuncType.new([] of T::ValueType, [] of T::ValueType)
      tags = {R::Tag.new(store, type), R::Tag.new(store, type, shared: true)}
      tags.map(&.shared?).should eq({false, true})
      tags.each do |tag|
        linker = R::Linker.new.define_host_function("h", "f", type, shared: true) { raise R::WasmException.new(tag, [] of V) }
        instance = shared_everything(<<-WAT, store: store, linker: linker)
          (type $f (shared (func))) (import "h" "f" (func $h (type $f)))
          (func (export "f") (type $f) (block $l (try_table (catch_all $l) (call $h))))
          WAT
        if tag.shared?
          instance.call("f")
        else
          expect_raises(Awsm::Error::RuntimeError, "with a shared tag") { instance.call("f") }
        end
      end
    end
  end
end
