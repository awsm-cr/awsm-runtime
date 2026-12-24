module Awsm::Runtime
  # Bounds on what an instance may use.
  #
  # Structs and arrays have no limit of their own, except that a single array may
  # not exceed 1 GiB. Limit instructions to bound how many a guest can allocate.
  #
  # ```
  # limits = Awsm::Runtime::ExecutionLimits.new(max_instructions: 1_000_000)
  # ```
  struct ExecutionLimits
    # Instructions that one call from the host may execute, including those of
    # calls it makes through host functions. Exceeding them raises
    # `GasExhausted`. Nil turns counting off, which makes code faster.
    getter max_instructions : UInt64?

    # Bytes of stack for one call from the host.
    getter max_stack_size : UInt32

    # Pages of 64 KiB that each memory may have.
    getter max_memory_pages : UInt64

    # Elements that each table may have.
    getter max_table_elements : UInt64

    def initialize(@max_instructions : UInt64? = nil, @max_stack_size : UInt32 = 1024_u32 * 1024,
                   @max_memory_pages : UInt64 = 65536_u64, @max_table_elements : UInt64 = 10_000_000_u64)
    end

    # No instruction limit, and memories and tables up to 4 GiB and ten million
    # elements.
    def self.default : ExecutionLimits
      new
    end

    # Limits for code that is not trusted to finish: 100 million instructions,
    # 64 MiB per memory and ten thousand elements per table.
    def self.strict : ExecutionLimits
      new(max_instructions: 100_000_000_u64, max_memory_pages: 1024_u64, max_table_elements: 10_000_u64)
    end
  end
end
