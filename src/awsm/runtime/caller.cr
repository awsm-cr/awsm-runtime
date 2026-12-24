module Awsm::Runtime
  # The guest side of a host function call: which module instance is calling.
  #
  # Host functions that read or write guest memory must use the caller's memory,
  # because one `Store` can hold many instances.
  #
  # ```
  # linker.define_host_function("env", "log", type) do |caller, args|
  #   memory = caller.memory?("memory") || raise "guest exports no memory"
  #   puts String.new(memory.read(args[0].as_i32.to_u32!, args[1].as_i32.to_u32!))
  #   [] of Awsm::Value
  # end
  # ```
  struct Caller
    # The calling instance, or `nil` when the host invoked the function directly.
    getter instance : ModuleInstance?

    # :nodoc:
    def initialize(@instance : ModuleInstance?)
    end

    # The calling instance's exported memory called *name*, if there is one.
    def memory?(name : String = "memory") : Memory?
      @instance.try &.exported_memory?(name)
    end
  end
end
