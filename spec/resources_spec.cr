require "./spec_helper"

# Calls the block with about *size* bytes of native stack left.
private def with_stack(size : Int32, &block : ->) : Nil
  padding = uninitialized UInt8[2048]
  padding.to_unsafe[0] = 1_u8
  R::NativeStack.left > size ? with_stack(size, &block) : block.call
  padding.to_unsafe[1] = padding.to_unsafe[0]
end

private ALLOCATE = <<-WAT
  (module (type $bytes (array i8))
    (func (export "f") (param $count i32)
      (loop
        (drop (array.new_default $bytes (i32.const 900000)))
        (br_if 0 (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))))
  WAT

describe "What guests cost the host" do
  {"block", "loop", "if"}.each do |kind|
    it "compiles deeply nested functions (#{kind}) when hardly any stack is left" do
      depth = 4000
      open = kind == "if" ? "(if (i32.const 1) (then " : "(#{kind} "
      close = kind == "if" ? "))" : ")"
      instance = instantiate(<<-WAT)
        (module (func $deep (param i32) #{open * depth} (local.set 0 (i32.const 1)) #{close * depth})
          (func (export "f") (call $deep (i32.const 0))))
        WAT
      done = Channel(Nil).new
      spawn { with_stack(1100 << 10) { instance.call("f") }; done.send(nil) }
      done.receive
    end
  end

  it "reports what goes wrong while compiling on another stack" do
    expect_raises(ArgumentError, "why") do
      R::NativeStack.with(UInt64::MAX) { raise ArgumentError.new("why") if R::NativeStack.left > 0; 1 }
    end
    R::NativeStack.with(UInt64::MAX) { nil }.should be_nil
    R::NativeStack.with(1_u64) { Fiber.current }.should be Fiber.current
  end

  it "measures the objects of all stores that wait at once" do
    # Something for the collector to look at.
    heap = Array.new(500_000) { [0] }
    limits = R::ExecutionLimits.new(max_object_memory: 4_u64 << 20)
    stores, count = 8, 100
    done = Channel(::Exception?).new
    before = GC.prof_stats.gc_no
    stores.times do
      instance = instantiate(ALLOCATE, limits)
      spawn do
        instance.call("f", [V.i32(count)])
        done.send(nil)
      rescue error
        done.send(error)
      end
    end
    stores.times { done.receive.should be_nil }
    # Each store has to be measured for every fourth object, or more often.
    (GC.prof_stats.gc_no - before).should be < stores * count // 4 // 2
    heap.size.should eq 500_000
  end

  it "can interrupt guests that wait for memory" do
    # Enough for some arrays that the collector takes for reachable.
    instance = instantiate(ALLOCATE, R::ExecutionLimits.new(max_object_memory: 8_u64 << 20))
    done = Channel(::Exception?).new
    spawn do
      instance.call("f", [V.i32(0)])
      done.send(nil)
    rescue error
      done.send(error)
    end
    sleep 20.milliseconds
    instance.store.interrupt
    done.receive.should be_a R::Interrupted
  end

  it "frees memories that nobody uses, although the collector does not know their size" do
    compiled = R::CompiledModule.new(Awsm::Text::Parser.parse(%[(module (memory 512))]))
    # 6.25 GiB altogether.
    200.times { R::ModuleInstance.new(R::Store.new, compiled) }
    R::Reservation.accessible.should be < 2_u64 << 30
  end

  # Memories with 64-bit addresses are checked against a size in a register.
  {"memory.fill (i64.const 0) (i32.const 1) (i64.const 65536)", "memory.copy (i64.const 0) (i64.const 8) (i64.const 65000)",
   "array.fill $bytes (global.get $array) (i32.const 0) (i32.const 1) (i32.const 1000000)"}.each do |work|
    TIERS.each do |tier|
      it "notices that memory grew during #{work.split.first} (#{tier})" do
        instance = instantiate(<<-WAT, tier: tier)
          (module (type $bytes (array (mut i8)))
            (memory i64 1 10)
            (global $array (ref $bytes) (array.new_default $bytes (i32.const 1000000)))
            (func (export "grow") (drop (memory.grow (i64.const 5))))
            ;; Nothing else in the loop lets others run after the work.
            (func (export "f") (param $times i32) (result i64)
              (loop
                (#{work})
                (if (i64.ne (memory.size) (i64.const 1)) (then (return (i64.load (i64.const 300000)))))
                (br_if 0 (local.tee $times (i32.sub (local.get $times) (i32.const 1)))))
              (i64.const -1)))
          WAT
        spawn { instance.call("grow") }
        instance.call("f", [V.i32(1_000_000)]).should eq [V.i64(0)]
      end
    end
  end
end
