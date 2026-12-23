require "spec"
require "file_utils"

ENV["AWSM_LOG_SILENT"] = "1"
FileUtils.mkdir_p("spec/fixtures")

require "../src/awsm-runtime"
require "awsm-wasm"
require "awsm-wat"
require "awsm-wast"
require "awsm-validator"
