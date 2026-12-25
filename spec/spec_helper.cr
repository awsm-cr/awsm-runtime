require "spec"

# `crystal spec -Dmt` spreads the fibers of the specs over several threads.
{% if flag?(:mt) %}
  Fiber::ExecutionContext.default.resize(4)
{% end %}

require "awsm-wasm"
require "awsm-wat"
require "../src/awsm-runtime"

alias R = Awsm::Runtime
alias V = Awsm::Value

TIERS = {Awsm::JIT::Tier::Baseline, Awsm::JIT::Tier::Optimized}

NOTHING = Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [] of Awsm::Types::ValueType)

def instantiate(source : String, limits = R::ExecutionLimits.default, store = R::Store.new, linker = R::Linker.new, tier = Awsm::JIT::Tier::Automatic) : R::ModuleInstance
  R::ModuleInstance.new(store, R::CompiledModule.new(Awsm::Text::Parser.parse(source), tier), linker, limits)
end

def expect_trap(message : String, &block) : Awsm::Error::Trap
  expect_raises(Awsm::Error::Trap, message, &block)
end
