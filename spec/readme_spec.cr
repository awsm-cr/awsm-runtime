require "spec"

# Compiles and runs the examples in the README, as a reader would.
describe "README.md" do
  root = File.expand_path("..", __DIR__)
  snippets = File.read(File.join(root, "README.md")).scan(/^```crystal\n(.*?)^```/m).map(&.[1])
  outputs = ["guest: 2\n5\n", "8\n", "8\n"]

  it "has no example that is not run" do
    snippets.size.should eq outputs.size
  end

  snippets.zip(outputs).each_with_index(1) do |(snippet, expected), number|
    it "has an example #{number} that works" do
      path = File.tempname("readme", ".cr")
      File.write(path, snippet)
      output, error = IO::Memory.new, IO::Memory.new
      paths = {File.join(root, "lib"), File.join(root, "src"), ENV["CRYSTAL_PATH"]? || `crystal env CRYSTAL_PATH`.strip}
      begin
        Process.run("crystal", ["run", "--no-color", path], env: {"CRYSTAL_PATH" => paths.join(':')}, output: output, error: error)
        {output.to_s, error.to_s}.should eq({expected, ""})
      ensure
        File.delete(path)
      end
    end
  end
end
