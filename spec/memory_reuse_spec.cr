require "./spec_helper"

# Fills its memory with a number, and checks it. Page 0 is not special.
private OWNER = <<-WAT
  (module
    (memory (export "memory") 1 64 %s)
    (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
    (func (export "at") (param i32) (result i32) (i32.load (local.get 0)))
    (func (export "fill") (param $value i64) (local $at i32)
      (loop $next
        (i64.store (local.get $at) (local.get $value))
        (local.set $at (i32.add (local.get $at) (i32.const 1024)))
        (br_if $next (i32.lt_u (local.get $at) (i32.mul (memory.size) (i32.const 65536))))))
    ;; How many of these places have another number.
    (func (export "others") (param $value i64) (result i32) (local $at i32) (local $count i32)
      (loop $next
        (local.set $count (i32.add (local.get $count) (i64.ne (i64.load (local.get $at)) (local.get $value))))
        (local.set $at (i32.add (local.get $at) (i32.const 1024)))
        (br_if $next (i32.lt_u (local.get $at) (i32.mul (memory.size) (i32.const 65536)))))
      (local.get $count)))
  WAT

private class Tenant
  getter instance : R::ModuleInstance
  getter mark : Int64

  def initialize(compiled : R::CompiledModule, @mark : Int64, @pages : Int32)
    @instance = R::ModuleInstance.new(R::Store.new, compiled)
    @instance.call("grow", [V.i32(@pages - 1)])
  end

  def others(mark : Int64) : Int32
    @instance.call("others", [V.i64(mark)]).first.as_i32
  end

  # What is wrong with new memory, if anything.
  def move_in : String?
    return "it was not empty" unless others(0_i64) == 0
    @instance.call("fill", [V.i64(@mark)])
    nil
  end

  # What is wrong with memory that has been in use.
  def check : String?
    return "somebody else wrote to it" unless others(@mark) == 0
    # The memory before may have been larger.
    {@pages * 65_536, 64 * 65_536, -4}.each do |address|
      @instance.call("at", [V.i32(address)])
      return "#{address} is accessible"
    rescue Awsm::Error::Trap
    end
  end
end

describe R::Reservation do
  it "gives nothing of a memory to the next one, on any thread" do
    modules = {"", "shared"}.map { |shared| R::CompiledModule.new(Awsm::Text::Parser.parse(OWNER % shared)) }
    context = Fiber::ExecutionContext::Parallel.new("tenants", 4)
    problems = Channel(String?).new(8)
    8.times do |number|
      context.spawn do
        random = Random.new(number)
        # Some memories stay in use while others come and go.
        tenants = [] of Tenant
        problem = nil
        60.times do |round|
          tenant = Tenant.new(modules.sample(random), (number * 1000 + round + 1).to_i64, random.rand(1..12))
          problem ||= tenant.move_in
          tenants << tenant
          problem ||= tenants.sample(random).check
          tenants.delete_at(random.rand(tenants.size)) if tenants.size > 4
          GC.collect if round % 10 == number
          Fiber.yield
        end
        tenants.each { |tenant| problem ||= tenant.check }
        problems.send(problem)
      rescue error
        problems.send(error.inspect_with_backtrace)
      end
    end
    8.times { problems.receive.should be_nil }
  end
end
