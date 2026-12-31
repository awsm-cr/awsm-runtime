module Awsm::Runtime
  # :nodoc:
  #
  # The stack of the current fiber, which generated code shares with everything it
  # calls.
  module NativeStack
    # What the compiler needs for blocks that are nested as deep as possible. Guests
    # decide how much is left when they first call a function.
    COMPILER = 5_u64 << 20

    # Bytes that are left to *fiber*, which must be the current one.
    def self.left(fiber : Fiber = Fiber.current) : UInt64
      marker = 0
      pointerof(marker).address &- fiber.@stack.pointer.address
    end

    # Runs the block with at least *size* bytes, on another fiber if there are fewer
    # left. A fiber of its own has 8 MiB, and holds no `Store`.
    def self.with(size : UInt64, &block : -> T) : T forall T
      return block.call if left >= size
      # `T` can be a pointer, which a union could not be cast to.
      results = [] of T
      failure = nil.as(::Exception?)
      done = Channel(Nil).new
      spawn(name: "awsm-stack") do
        results << block.call
      rescue error
        failure = error
      ensure
        done.send(nil)
      end
      done.receive
      failure.try { |error| raise error }
      results.first
    end
  end
end
