require "awsm-ast"
require "awsm-validator"
require "awsm-asm"
require "awsm-jit"
require "./awsm/runtime/store"
require "./awsm/runtime/execution_limits"
require "./awsm/runtime/errors"
require "./awsm/runtime/slots"
require "./awsm/runtime/cells"
require "./awsm/runtime/segment"
require "./awsm/runtime/memory"
require "./awsm/runtime/externs"
require "./awsm/runtime/function"
require "./awsm/runtime/linker"
require "./awsm/runtime/compiled_module"
require "./awsm/runtime/bulk"
require "./awsm/runtime/objects"
require "./awsm/runtime/activation"
require "./awsm/runtime/helpers"
require "./awsm/runtime/instance"

# WebAssembly in pure Crystal, made of the shards at https://github.com/awsm-cr.
module Awsm
end
