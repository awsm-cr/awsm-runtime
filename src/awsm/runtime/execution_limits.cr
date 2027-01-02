module Awsm::Runtime
  # Bounds on what an instance may use.
  #
  # ```
  # limits = Awsm::Runtime::ExecutionLimits.new(max_instructions: 1_000_000)
  # ```
  struct ExecutionLimits
    # Instructions that one call from the host may execute, including those of
    # calls it makes through host functions. Exceeding them raises
    # `GasExhausted`. Nil turns counting off, which makes code faster.
    getter max_instructions : UInt64?

    # Bytes of stack for one call from the host. Calls that it makes through
    # host functions use the same stack, unless they may use a larger one.
    getter max_stack_size : UInt32

    # Pages of 64 KiB that each memory may have.
    getter max_memory_pages : UInt64

    # Elements that each table may have.
    getter max_table_elements : UInt64

    # Bytes that all memories and tables of the store may take together when one
    # that the instance defines is created or grows.
    getter max_total_memory : UInt64

    # Bytes that the elements of one garbage collected array may take. Creating a
    # larger one traps. More than 1 GiB is never allowed.
    getter max_array_size : UInt64

    # Bytes that all structs, arrays and exceptions of the store may take together
    # when the instance creates another. Exceeding that traps, and so may using
    # more than seven eighths of it.
    getter max_object_memory : UInt64

    # Work that validating and compiling for all instances of the store may take
    # together, in units of `Awsm::WorkLimit`, or nil for any amount. Exceeding it
    # when a function is first called raises `Error::WorkLimitExceeded`. Functions
    # that were compiled before keep working. With a limit, functions are not optimized
    # on another thread, but by the program that uses them.
    getter max_compile_work : UInt64?

    # Creates execution limits with the given resource bounds. *max_array_size*
    # is clamped to `Objects::MAX_SIZE`.
    def initialize(@max_instructions : UInt64? = nil, @max_stack_size : UInt32 = 1024_u32 * 1024,
                   @max_memory_pages : UInt64 = 65536_u64, @max_table_elements : UInt64 = 10_000_000_u64,
                   max_array_size : UInt64 = Objects::MAX_SIZE, @max_object_memory : UInt64 = 4_u64 << 30,
                   @max_total_memory : UInt64 = 8_u64 << 30, @max_compile_work : UInt64? = nil)
      @max_array_size = Math.min(max_array_size, Objects::MAX_SIZE)
    end

    # No limit for instructions and compiling, memories up to 4 GiB, tables up to ten million elements,
    # 8 GiB for all of them, arrays up to 1 GiB, and 4 GiB for all objects.
    def self.default : ExecutionLimits
      new
    end

    # Limits for code that is not trusted to finish: 100 million instructions,
    # 64 MiB per memory and for all objects, 128 MiB for all memories and tables,
    # ten thousand elements per table, 1 MiB per array, and 100 million units of
    # work for compiling, which is enough for some megabytes of code.
    def self.strict : ExecutionLimits
      new(max_instructions: 100_000_000_u64, max_memory_pages: 1024_u64, max_table_elements: 10_000_u64, max_array_size: 1_u64 << 20,
        max_object_memory: 64_u64 << 20, max_total_memory: 128_u64 << 20,
        max_compile_work: 100_000_000_u64)
    end
  end
end
