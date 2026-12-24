describe "host functions and callers" do
  # (module (import "h" "f" (func)) (memory (export "memory") 2) (func (export "g") call 0))
  bytes = Bytes[0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, 4, 1, 0x60, 0, 0, 2, 7, 1, 1, 0x68, 1, 0x66, 0, 0, 3, 2, 1, 0, 5, 3, 1, 0, 2, 7, 14, 2, 6, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 2, 0, 1, 0x67, 0, 1, 10, 6, 1, 4, 0, 0x10, 0, 11]
  type = Awsm::Types::FuncType.new([] of Awsm::Types::ValueType, [] of Awsm::Types::ValueType)

  it "tells the host function which instance called it" do
    pages = nil
    linker = Awsm::Runtime::Linker.new
    linker.define_host_function("h", "f", type) do |caller, _|
      pages = caller.memory?("memory").try(&.size)
      caller.memory?("nope").should be_nil
      [] of Awsm::Value
    end
    linker.instantiate(Awsm::Runtime::Store.new, Awsm::Binary::Parser.parse(bytes)).call("g", [] of Awsm::Value)
    pages.should eq 2
  end

  it "propagates host exceptions unchanged" do
    linker = Awsm::Runtime::Linker.new
    linker.define_host_function("h", "f", type) { |_, _| raise ArgumentError.new("mine") }
    instance = linker.instantiate(Awsm::Runtime::Store.new, Awsm::Binary::Parser.parse(bytes))
    expect_raises(ArgumentError, "mine") { instance.call("g", [] of Awsm::Value) }
  end
end
