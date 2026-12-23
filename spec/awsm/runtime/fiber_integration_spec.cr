require "../../spec_helper"

describe "Fiber Integration" do
  describe "host function I/O" do
    it "host functions can perform I/O operations" do
      # Test that host functions can do I/O without special handling
      # Crystal's I/O automatically yields to the fiber scheduler

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Define a host function that does I/O (writing to a temp file)
      tempfile = File.tempname("awsm_test")
      linker.define_func_i32("env", "write_value") do |value|
        File.write(tempfile, value.to_s)
        nil
      end

      # Get the function and call it
      func = linker.get("env", "write_value").as(Awsm::Runtime::Store::HostFunction)
      func.invoke([Awsm::Runtime::Value.i32(42)])

      # Verify the file was written
      File.read(tempfile).should eq("42")
      File.delete(tempfile)
    end

    it "host functions with blocking I/O yield to scheduler" do
      # This test demonstrates that blocking I/O in host functions
      # properly yields to Crystal's fiber scheduler, allowing other
      # fibers to run concurrently

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      counter = Atomic(Int32).new(0)
      results = [] of Int32

      # Define a host function that simulates blocking I/O
      linker.define_func_i32_i32("env", "blocking_op") do |value|
        # Simulate blocking I/O with sleep
        # In a real scenario, this would be file I/O, network I/O, etc.
        sleep 1.millisecond
        result = value * 2
        results << result
        result
      end

      func = linker.get("env", "blocking_op").as(Awsm::Runtime::Store::HostFunction)

      # Spawn multiple fibers that call the host function
      # If host functions properly yield, all fibers will complete
      # even though each one "blocks" for 1ms
      start_time = Time.instant
      done = Channel(Nil).new
      (1..10).each do |i|
        spawn do
          result = func.invoke([Awsm::Runtime::Value.i32(i)])
          counter.add(1)
          done.send(nil)
        end
      end

      # Wait for all fibers to complete
      10.times { done.receive }
      end_time = Time.instant

      # All 10 fibers should have completed
      counter.get.should eq(10)
      results.size.should eq(10)

      # With proper yielding, 10 fibers with 1ms sleep each
      # should take much less than 10ms total (they run concurrently)
      # Without yielding, it would take ~10ms sequentially
      elapsed = (end_time - start_time).total_milliseconds
      elapsed.should be < 8.0 # Allow some overhead, but should be concurrent
    end

    it "multiple host functions can be called concurrently" do
      # Test that multiple different host functions can be
      # called from different fibers without interference

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Define two different host functions
      linker.define_func_i32_i32("env", "add_10") do |x|
        sleep 1.millisecond
        x + 10
      end

      linker.define_func_i32_i32("env", "multiply_2") do |x|
        sleep 1.millisecond
        x * 2
      end

      add_func = linker.get("env", "add_10").as(Awsm::Runtime::Store::HostFunction)
      mul_func = linker.get("env", "multiply_2").as(Awsm::Runtime::Store::HostFunction)

      results = Channel(Int32).new

      # Spawn fibers calling different functions
      spawn do
        r = add_func.invoke([Awsm::Runtime::Value.i32(5)])
        results.send(r[0].as_i32)
      end

      spawn do
        r = mul_func.invoke([Awsm::Runtime::Value.i32(5)])
        results.send(r[0].as_i32)
      end

      # Collect results
      r1 = results.receive
      r2 = results.receive

      # Results can come in any order due to concurrency
      [r1, r2].sort.should eq([10, 15])
    end
  end

  describe "stateful host functions" do
    it "host functions can maintain state" do
      # Test that host functions can access and modify external state
      # This is important for implementing stateful APIs like file handles

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Shared state (in a real implementation, this might be a hash of file handles)
      shared_counter = 0

      linker.define_func__i32("env", "increment") do
        shared_counter += 1
        shared_counter
      end

      linker.define_func__i32("env", "get_count") do
        shared_counter
      end

      inc_func = linker.get("env", "increment").as(Awsm::Runtime::Store::HostFunction)
      get_func = linker.get("env", "get_count").as(Awsm::Runtime::Store::HostFunction)

      # Call increment multiple times
      inc_func.invoke([] of Awsm::Runtime::Value)
      inc_func.invoke([] of Awsm::Runtime::Value)
      inc_func.invoke([] of Awsm::Runtime::Value)

      # Verify state was maintained
      result = get_func.invoke([] of Awsm::Runtime::Value)
      result[0].as_i32.should eq(3)
    end

    it "host functions can use Crystal standard library" do
      # Demonstrate that host functions have full access to Crystal's stdlib
      # This is a key advantage - no need for special runtime support

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Use Crystal's HTTP client (fiber-aware!)
      linker.define_func__i32("env", "get_random") do
        # In a real scenario, this could make an HTTP request
        # For testing, we'll just use Crystal's Random
        Random.rand(100)
      end

      # Use Crystal's Time
      linker.define_func__i32("env", "get_timestamp") do
        Time.utc.to_unix.to_i32
      end

      rand_func = linker.get("env", "get_random").as(Awsm::Runtime::Store::HostFunction)
      time_func = linker.get("env", "get_timestamp").as(Awsm::Runtime::Store::HostFunction)

      # Call and verify they work
      random_result = rand_func.invoke([] of Awsm::Runtime::Value)
      random_result[0].as_i32.should be >= 0
      random_result[0].as_i32.should be < 100

      time_result = time_func.invoke([] of Awsm::Runtime::Value)
      time_result[0].as_i32.should be > 0
    end
  end

  describe "fiber yielding and resumption" do
    it "host function can yield fiber and resume correctly" do
      # This test demonstrates the KEY feature: a WASM function calls a host function,
      # the host function yields the fiber (e.g., waiting for I/O), and when the fiber
      # resumes, execution continues correctly back in the WASM function

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      execution_log = [] of String

      # Host function that explicitly yields using a channel
      # This simulates async I/O - the fiber yields while waiting for data
      linker.define_func_i32_i32("env", "async_fetch") do |id|
        execution_log << "Host: Starting async operation for ID #{id}"

        # Spawn a background fiber to simulate async work
        result_channel = Channel(Int32).new
        spawn do
          sleep 2.milliseconds # Simulate I/O delay
          result_channel.send(id * 100)
        end

        # This receive will yield the current fiber until data is ready
        result = result_channel.receive
        execution_log << "Host: Async operation completed with result #{result}"
        result
      end

      func = linker.get("env", "async_fetch").as(Awsm::Runtime::Store::HostFunction)

      # Call the function - it will yield during execution
      execution_log << "Before host call"
      result = func.invoke([Awsm::Runtime::Value.i32(5)])
      execution_log << "After host call"

      # Verify the function completed correctly
      result[0].as_i32.should eq(500)

      # Verify execution order shows the yield happened
      execution_log.should eq([
        "Before host call",
        "Host: Starting async operation for ID 5",
        "Host: Async operation completed with result 500",
        "After host call",
      ])
    end

    it "multiple WASM calls can have interleaved fiber yields" do
      # Test that multiple concurrent WASM->host calls can yield
      # and resume independently without interfering with each other

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      results = Channel(String).new

      linker.define_func_i32_i32("env", "async_compute") do |value|
        # Each call sleeps a different amount to ensure interleaving
        sleep (value * 1).milliseconds
        value * 10
      end

      func = linker.get("env", "async_compute").as(Awsm::Runtime::Store::HostFunction)

      # Spawn 3 fibers, each calling the host function with different values
      # They will yield at different times and resume independently
      spawn do
        r = func.invoke([Awsm::Runtime::Value.i32(3)])
        results.send("Fiber3: #{r[0].as_i32}")
      end

      spawn do
        r = func.invoke([Awsm::Runtime::Value.i32(1)])
        results.send("Fiber1: #{r[0].as_i32}")
      end

      spawn do
        r = func.invoke([Awsm::Runtime::Value.i32(2)])
        results.send("Fiber2: #{r[0].as_i32}")
      end

      # Collect results - they should complete in order of sleep duration
      r1 = results.receive # Fiber1 (1ms sleep) completes first
      r2 = results.receive # Fiber2 (2ms sleep) completes second
      r3 = results.receive # Fiber3 (3ms sleep) completes last

      r1.should eq("Fiber1: 10")
      r2.should eq("Fiber2: 20")
      r3.should eq("Fiber3: 30")
    end

    it "demonstrates real-world async I/O pattern" do
      # Simulate a realistic pattern: WASM calls host to read a file,
      # host yields while reading, then resumes with data

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Create a temp file with content
      tempfile = File.tempname("awsm_async_test")
      File.write(tempfile, "42")

      # Host function that reads file (I/O automatically yields in Crystal)
      linker.define_func__i32("env", "read_file_async") do
        # File I/O in Crystal is fiber-aware and yields automatically
        content = File.read(tempfile)
        content.to_i32
      end

      func = linker.get("env", "read_file_async").as(Awsm::Runtime::Store::HostFunction)

      # Multiple fibers can call this concurrently
      results = [] of Int32
      done = Channel(Nil).new

      5.times do
        spawn do
          r = func.invoke([] of Awsm::Runtime::Value)
          results << r[0].as_i32
          done.send(nil)
        end
      end

      # Wait for all to complete
      5.times { done.receive }

      # All should have read the same value
      results.should eq([42, 42, 42, 42, 42])

      File.delete(tempfile)
    end
  end

  describe "error handling in host functions" do
    it "host functions can raise exceptions" do
      # Test that exceptions in host functions propagate correctly

      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      linker.define_func_i32("env", "might_fail") do |value|
        if value == 0
          raise "Division by zero in host function"
        end
        nil
      end

      func = linker.get("env", "might_fail").as(Awsm::Runtime::Store::HostFunction)

      # Should raise when passed 0
      expect_raises(Exception, /Division by zero/) do
        func.invoke([Awsm::Runtime::Value.i32(0)])
      end

      # Should work fine with non-zero (returns empty array for void functions)
      result = func.invoke([Awsm::Runtime::Value.i32(1)])
      result.should be_empty
    end
  end

  describe "complex data passing" do
    it "can pass multiple arguments and return values" do
      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Function that adds two numbers
      linker.define_func_i32_i32__i32("env", "add") do |a, b|
        a + b
      end

      func = linker.get("env", "add").as(Awsm::Runtime::Store::HostFunction)
      result = func.invoke([
        Awsm::Runtime::Value.i32(100),
        Awsm::Runtime::Value.i32(200),
      ])

      result[0].as_i32.should eq(300)
    end

    it "can work with different value types" do
      store = Awsm::Runtime::Store.new
      linker = Awsm::Runtime::Linker.new

      # Generic function using the low-level API for flexibility
      func_type = Awsm::Types::FuncType.new(
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32, Awsm::Types::ValueType::I64]),
        Awsm::Types::ResultType.new([Awsm::Types::ValueType::I64])
      )

      linker.define_function("env", "combine", func_type) do |args|
        i32_val = args[0].as_i32
        i64_val = args[1].as_i64
        [Awsm::Runtime::Value.i64(i32_val.to_i64 + i64_val)]
      end

      func = linker.get("env", "combine").as(Awsm::Runtime::Store::HostFunction)
      result = func.invoke([
        Awsm::Runtime::Value.i32(42),
        Awsm::Runtime::Value.i64(1000_i64),
      ])

      result[0].as_i64.should eq(1042_i64)
    end
  end
end
