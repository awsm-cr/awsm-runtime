module Awsm::Runtime
  # A validated module and the machine code of its functions, which are compiled
  # when they are first called.
  #
  # Instances created from the same `CompiledModule` share that code.
  #
  # ```
  # compiled = Awsm::Runtime::CompiledModule.new(mod)
  # a = Awsm::Runtime::ModuleInstance.new(store, compiled)
  # b = Awsm::Runtime::ModuleInstance.new(store, compiled)
  # ```
  class CompiledModule
    # The validated WebAssembly AST module.
    getter module : AST::Module
    # :nodoc:
    getter info : JIT::ModuleInfo
    @code : JIT::ModuleCode?
    @metered_code : JIT::ModuleCode?

    # Raises `Error::ValidationError` unless *mod* is valid. It must not change
    # afterwards. *tier* only affects speed.
    #
    # With *shared_everything*, the module may use the shared-everything-threads
    # proposal. That is unfinished: modules may need to change along with it.
    def initialize(mod : AST::Module, @tier : JIT::Tier = JIT::Tier::Automatic, *, shared_everything : Bool = false)
      @module = mod
      @info = JIT::ModuleInfo.new(mod, Validation::Validator.validate(mod, shared_everything: shared_everything))
      # Computed on first use, which threads sharing the module must not do at once.
      @info.layout
      @lock = Sync::RWLock.new
      @expressions = {} of UInt64 => Void*
    end

    # :nodoc:
    # Machine code of the module, which counts instructions if *metered*.
    def code(metered : Bool = false) : JIT::ModuleCode
      ready = @lock.read { metered ? @metered_code : @code }
      ready || @lock.write do
        if metered
          @metered_code ||= JIT::ModuleCode.new(@info, true, @tier)
        else
          @code ||= JIT::ModuleCode.new(@info, false, @tier)
        end
      end
    end

    # Compiles all functions now, with all optimizations, unless the tier is `Baseline`.
    # Only instances that are made afterwards are sure to use that from the start.
    # *metered* is about those whose limits have `max_instructions`.
    #
    # ```
    # compiled = Awsm::Runtime::CompiledModule.new(mod)
    # compiled.precompile
    # ```
    def precompile(metered : Bool = false) : Nil
      code(metered).compile_all
    end

    # :nodoc:
    # Machine code of a constant expression of the module.
    def expression(body : AST::Expression, type : Types::ValueType) : Void*
      @lock.read { @expressions[body.object_id]? } || begin
        address = code.compile_expression(body, type)
        @lock.write { @expressions[body.object_id] = address }
      end
    end
  end
end
