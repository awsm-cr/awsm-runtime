# Core WebAssembly runtime execution, memory, store, and host-interop types.
#
# ```
# store = Awsm::Runtime::Store.new
# limits = Awsm::Runtime::ExecutionLimits.default
# executor = Awsm::Runtime::Executor.new(store, limits)
# ```
module Awsm::Runtime
  # Configuration for execution limits to prevent DoS attacks and resource exhaustion.
  #
  # `ExecutionLimits` allows you to control resource usage when executing WebAssembly code,
  # which is essential for running untrusted code safely. Limits can be applied to:
  # - Instruction count (gas metering)
  # - Call stack depth
  # - Memory size
  # - Table size
  # - Number of memories and tables
  #
  # ## Preset Configurations
  #
  # Three preset configurations are provided:
  # - `unlimited`: No limits (suitable for trusted code)
  # - `default`: Reasonable limits for production use
  # - `strict`: Tight limits for untrusted code
  #
  # ## Example
  #
  # ```
  # # Use strict limits for untrusted code
  # limits = Awsm::Runtime::ExecutionLimits.strict
  # executor = Awsm::Runtime::Executor.new(store, limits)
  #
  # # Or create custom limits
  # limits = Awsm::Runtime::ExecutionLimits.new(
  #   max_instructions: 5_000_000_u64,
  #   max_call_depth: 512_u32
  # )
  # ```
  struct ExecutionLimits
    # Maximum number of instructions to execute before throwing `GasExhausted`.
    #
    # Set to nil for unlimited instruction execution.
    getter max_instructions : UInt64?

    # Maximum call stack depth before throwing `CallStackLimitExceeded`.
    #
    # Set to nil for unlimited call depth.
    getter max_call_depth : UInt32?

    # Maximum memory size in pages (1 page = 64KB).
    #
    # Set to nil to use the module's declared maximum (if any).
    getter max_memory_pages : UInt32?

    # Maximum table size in elements.
    #
    # Set to nil to use the module's declared maximum (if any).
    getter max_table_elements : UInt32?

    # Maximum number of memories allowed in a module.
    #
    # Defaults to 1 for WebAssembly 1.0 compliance.
    getter max_memories : UInt32

    # Maximum number of tables allowed in a module.
    #
    # Defaults to 1 for WebAssembly 1.0 compliance.
    getter max_tables : UInt32

    # Creates a new execution limits configuration.
    #
    # Parameters:
    # - `max_instructions`: Maximum instruction count (nil = unlimited)
    # - `max_call_depth`: Maximum call stack depth (nil = unlimited)
    # - `max_memory_pages`: Maximum memory size in pages (nil = use module's max)
    # - `max_table_elements`: Maximum table size in elements (nil = use module's max)
    # - `max_memories`: Maximum number of memories (default: 1)
    # - `max_tables`: Maximum number of tables (default: 1)
    def initialize(
      @max_instructions : UInt64? = nil,
      @max_call_depth : UInt32? = nil,
      @max_memory_pages : UInt32? = nil,
      @max_table_elements : UInt32? = nil,
      @max_memories : UInt32 = 1_u32,
      @max_tables : UInt32 = 1_u32,
    )
    end

    # Creates an unlimited execution configuration.
    #
    # No limits are enforced on instruction count, call depth, memory, or table size.
    # This is suitable for trusted code where performance is critical.
    #
    # Returns a new `ExecutionLimits` instance with no restrictions.
    def self.unlimited : ExecutionLimits
      new(
        max_instructions: nil,
        max_call_depth: nil,
        max_memory_pages: nil,
        max_table_elements: nil,
        max_memories: 100_u32,
        max_tables: 100_u32
      )
    end

    # Creates default execution limits suitable for production use.
    #
    # Provides reasonable limits that allow most legitimate programs to run
    # while preventing excessive resource consumption:
    # - 100 million instructions
    # - 256 call stack frames
    # - 4GB memory (65536 pages)
    # - 10 million table elements
    #
    # Returns a new `ExecutionLimits` instance with default restrictions.
    def self.default : ExecutionLimits
      new(
        max_instructions: 100_000_000_u64,  # 100 million instructions
        max_call_depth: 256_u32,            # 256 call frames (safe for host stack)
        max_memory_pages: 65536_u32,        # 4GB (65536 * 64KB)
        max_table_elements: 10_000_000_u32, # 10 million table elements
        max_memories: 1_u32,
        max_tables: 1_u32
      )
    end

    # Creates strict execution limits for untrusted code.
    #
    # Provides tight limits suitable for running untrusted WebAssembly code
    # in a sandboxed environment:
    # - 1 million instructions
    # - 256 call stack frames
    # - 64MB memory (1024 pages)
    # - 10,000 table elements
    #
    # Returns a new `ExecutionLimits` instance with strict restrictions.
    def self.strict : ExecutionLimits
      new(
        max_instructions: 1_000_000_u64, # 1 million instructions
        max_call_depth: 256_u32,         # 256 call frames
        max_memory_pages: 1024_u32,      # 64MB (1024 * 64KB)
        max_table_elements: 10_000_u32,  # 10k table elements
        max_memories: 1_u32,
        max_tables: 1_u32
      )
    end
  end
end
