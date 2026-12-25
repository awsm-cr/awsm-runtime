module Awsm::Runtime
  # Bounds on what an instance may use.
  #
  # There is no limit for all structs and arrays together, only for the size of each
  # array. Limit instructions as well to bound how many a guest can allocate.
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

    # Bytes that the elements of one garbage collected array may take. Creating a
    # larger one traps. More than 1 GiB is never allowed.
    getter max_array_size : UInt64

    def initialize(@max_instructions : UInt64? = nil, @max_stack_size : UInt32 = 1024_u32 * 1024,
                   @max_memory_pages : UInt64 = 65536_u64, @max_table_elements : UInt64 = 10_000_000_u64,
                   max_array_size : UInt64 = Objects::MAX_SIZE)
      @max_array_size = Math.min(max_array_size, Objects::MAX_SIZE)
    end

    # No instruction limit, and memories and tables up to 4 GiB and ten million
    # elements, and arrays up to 1 GiB.
    def self.default : ExecutionLimits
      new
    end

    # Limits for code that is not trusted to finish: 100 million instructions,
    # 64 MiB per memory, ten thousand elements per table and 1 MiB per array.
    def self.strict : ExecutionLimits
      new(max_instructions: 100_000_000_u64, max_memory_pages: 1024_u64, max_table_elements: 10_000_u64, max_array_size: 1_u64 << 20)
    end
  end
end
