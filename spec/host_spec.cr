require "./spec_helper"

private alias VT = Awsm::Types::ValueType

describe R::Linker do
  it "derives types of procs" do
    linker = R::Linker.new
    seen = [] of String
    linker.define("h", "none", -> { seen << "none"; nil })
    linker.define("h", "unsigned", ->(a : UInt32, b : UInt64) { {b, a} })
    linker.define("h", "floats", ->(a : Float32, b : Float64) { a.to_f64 + b })
    linker.define("h", "vector", ->(a : R::V128) { a })
    instance = instantiate(<<-WAT, linker: linker)
      (module
        (import "h" "none" (func))
        (import "h" "unsigned" (func (param i32 i64) (result i64 i32)))
        (import "h" "floats" (func (param f32 f64) (result f64)))
        (import "h" "vector" (func (param v128) (result v128)))
        (export "none" (func 0)) (export "unsigned" (func 1)) (export "floats" (func 2)) (export "vector" (func 3)))
      WAT
    instance.call("none").should be_empty
    seen.should eq ["none"]
    instance.call("unsigned", [V.i32(-1), V.i64(-2)]).should eq [V.i64(-2), V.i32(-1)]
    instance.call("floats", [V.f32(1.5_f32), V.f64(2.25)]).should eq [V.f64(3.75)]
    vector = R::V128.new(1_u64, 2_u64)
    instance.call("vector", [V.v128(vector)])[0].as_v128.should eq vector
  end

  it "reports missing and mismatched imports" do
    linker = R::Linker.new
    error = expect_raises(Awsm::Error::ImportError, "unknown import") { instantiate(%[(module (import "a" "b" (func)))], linker: linker) }
    error.message.to_s.should contain "b"
    linker.define("a", "b", ->(x : Int32) { x })
    expect_raises(Awsm::Error::ImportError, "incompatible import type") { instantiate(%[(module (import "a" "b" (func)))], linker: linker) }
    expect_raises(Awsm::Error::ImportError, "incompatible import type") { instantiate(%[(module (import "a" "b" (memory 1)))], linker: linker) }
  end

  it "refuses functions of another store" do
    linker = R::Linker.new
    linker.define_instance("a", instantiate(%[(module (func (export "f")))]))
    expect_raises(Awsm::Error::ImportError, "another store") { instantiate(%[(module (import "a" "f" (func)))], linker: linker) }
  end
end

describe "host functions" do
  TIERS.each do |tier|
    describe tier do
      it "see and change the state of their caller" do
        linker = R::Linker.new
        seen = [] of V
        linker.define_host_function("h", "f", NOTHING) do |caller|
          instance = caller.instance.not_nil!
          seen << instance.export?("g").as(R::Global).value
          instance.export?("g").as(R::Global).value = V.i32(43)
          memory = caller.memory?.not_nil!
          memory.grow(1)
          memory.write(65536, 7)
          [] of V
        end
        instance = instantiate(<<-WAT, linker: linker, tier: tier)
          (module (import "h" "f" (func $f)) (memory (export "memory") 1) (global $g (export "g") (mut i32) (i32.const 1))
            (func (export "f") (result i32 i32)
              (global.set $g (i32.const 42)) (call $f) (global.get $g) (i32.load (i32.const 65536))))
          WAT
        instance.call("f").should eq [V.i32(43), V.i32(7)]
        seen.should eq [V.i32(42)]
      end

      it "raise through WebAssembly, which cannot catch it" do
        linker = R::Linker.new
        linker.define("h", "f", -> : Nil { raise "boom" })
        instance = instantiate(<<-WAT, linker: linker, tier: tier)
          (module (import "h" "f" (func $f)) (func (export "f") (block $h (try_table (catch_all $h) (call $f)))))
          WAT
        expect_raises(Exception, "boom") { instance.call("f") }
      end

      it "throw exceptions that WebAssembly can catch" do
        store, linker = R::Store.new, R::Linker.new
        tag = R::Tag.new(store, Awsm::Types::FuncType.new([VT::I32], [] of VT))
        linker.define("h", "tag", tag)
        linker.define_host_function("h", "f", NOTHING) { raise R::WasmException.new(tag, [V.i32(9)]) }
        instance = instantiate(<<-WAT, store: store, linker: linker, tier: tier)
          (module (import "h" "tag" (tag $t (param i32))) (import "h" "f" (func $f))
            (func (export "caught") (result i32) (block $h (result i32) (try_table (catch $t $h) (call $f)) (i32.const 0)))
            (func (export "uncaught") (call $f))
            (func (export "throw") (throw $t (i32.const 5))))
          WAT
        instance.call("caught").should eq [V.i32(9)]
        expect_raises(R::WasmException) { instance.call("uncaught") }.values.should eq [V.i32(9)]
        thrown = expect_raises(R::WasmException) { instance.call("throw") }
        thrown.tag.should be tag
        thrown.values.should eq [V.i32(5)]
      end

      it "may block without stopping other fibers" do
        linker = R::Linker.new
        channel = Channel(Int32).new
        linker.define("h", "f", -> { channel.receive })
        instance = instantiate(%[(module (import "h" "f" (func $f (result i32))) (func (export "f") (result i32) (call $f)))], linker: linker, tier: tier)
        results = Channel(Array(V)).new
        2.times { spawn { results.send(instance.call("f")) } }
        channel.send(1)
        channel.send(2)
        [results.receive, results.receive].map(&.[0].as_i32).sort!.should eq [1, 2]
      end
    end
  end

  it "must return what their type says" do
    linker = R::Linker.new
    linker.define_host_function("h", "f", Awsm::Types::FuncType.new([] of VT, [VT::I32])) { [] of V }
    instance = instantiate(%[(module (import "h" "f" (func (result i32))) (export "f" (func 0)))], linker: linker)
    expect_raises(Awsm::Error::Base) { instance.call("f") }
  end
end

describe R::Function do
  it "calls hosts and guests, and refuses wrong arguments" do
    store = R::Store.new
    double = R::Function.new(store, Awsm::Types::FuncType.new([VT::I32], [VT::I32])) { |_, args| [V.i32(args[0].as_i32 * 2)] }
    double.call([V.i32(21)]).should eq [V.i32(42)]
    expect_raises(Awsm::Error::Base) { double.call }
    expect_raises(Awsm::Error::Base) { double.call([V.i64(1_i64)]) }
  end

  it "is found by reference" do
    store = R::Store.new
    instance = instantiate(%[(module (table (export "t") funcref (elem $f)) (func $f (export "f") (result i32) (i32.const 3)))], store: store)
    function = instance.export?("f").as(R::Function)
    table = instance.export?("t").as(R::Table)
    store.function(table[0]).should eq function
    store.function(table[0]).not_nil!.call.should eq [V.i32(3)]
    host = R::Function.new(store, NOTHING) { [] of V }
    table[0] = host.to_value
    store.function(table[0]).should eq host
    store.function(V.null(V::Kind::FuncRef)).should be_nil
  end
end
