module Awsm::Runtime
  # Calls one function over and over without allocating memory.
  #
  # Arguments and results are raw bits in slots of eight bytes, which are not
  # checked: the caller has to know the type of the function. A `v128` takes two
  # slots. Only functions whose parameters and results are numbers can be prepared.
  #
  # ```
  # add = Awsm::Runtime::PreparedCall.new(instance.exports["add"].as(Awsm::Runtime::Function))
  # add.call do |slots|
  #   slots[0] = 1_u64
  #   slots[1] = 2_u64
  # end # => 3_u64
  # ```
  #
  # It can be used by several fibers, and by host functions that the function calls.
  class PreparedCall
    # The WebAssembly function invoked by this prepared call.
    getter function : Function

    # What the last call left for the next.
    @activation : Activation?

    # Raises `Error::TypeMismatch` if a parameter or result is a reference.
    def initialize(@function : Function)
      Slots.check_numbers(@function.type)
    end

    # Yields the slots for the arguments, calls the function and returns the first
    # slot of its results, or 0 if it has none.
    #
    # Of an `i32` or `f32`, only the lower half of the slot counts. Raises what
    # `Function#call` does.
    #
    # *fiber* must be the current one. Whoever knows it anyway can save a few
    # nanoseconds.
    def call(fiber : Fiber = Fiber.current, & : UInt64* ->) : UInt64
      result = 0_u64
      Activation.enter(@function, fiber) do |stack, base, size|
        yield base
        activation = @activation
        @activation = nil
        activation = Activation.perform(activation, @function, stack, base, size, fiber)
        @activation = activation
        result = base[0] unless @function.type.results.size == 0
      end
      result
    end
  end
end
