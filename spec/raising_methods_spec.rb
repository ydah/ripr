# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "ripr/core/analyzer"
require "ripr/core/raising_methods"

RSpec.describe Ripr::Core::RaisingMethods do
  def raising(source, files = {})
    Dir.mktmpdir("ripr-raising-methods") do |directory|
      Dir.chdir(directory) do
        files.each do |path, content|
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, content)
        end
        described_class.call("lib/port.rb" => source).keys
      end
    end
  end

  let(:source) { "class Port\n  def reject(text)\n    log(text)\n    raise ArgumentError, text\n  end\nend\n" }

  it "finds methods that end with raise or with a call of such a method" do
    expect(raising(source)).to eq([:reject])
    expect(raising("def self.reject = fail\ndef read = self.reject\ndef parse(x)\n  x\n  read\nend\n")).to eq(%i[reject read parse])
    expect(raising(source, "lib/other.rb" => "def reject(text) = raise(text)\n")).to eq([:reject])
  end

  it "keeps methods that can return, also in other files of the project" do
    [
      "def reject(x)\n  raise x if x\nend", "def reject(x)\n  return 1 if x\n  raise\nend", "def reject = raise(NotImplementedError)",
      "def reject\n  raise\nrescue StandardError\n  1\nend", "def reject; end", "def reject = other.raise", "def reject = reject"
    ].each { |code| expect(raising(code)).to be_empty, code }
    expect(raising(source, "test/fake_port.rb" => "class FakePort < Port\n  def reject(text) = text\nend\n")).to be_empty
    expect(raising(source, "lib/other.rb" => "def rejected = 1\nitems.reject { |item| item }\n")).to eq([:reject])
  end

  it "includes methods of Ruby that never return, unless the project defines them" do
    code = "def quit(error)\n  exit code_for(error)\nend\ndef leave = throw(:done)\n"
    expect(raising(code)).to eq(%i[exit throw quit leave])
    expect(raising(code, "lib/shell.rb" => "class Shell\n  def exit(code) = code\nend\n")).to eq(%i[throw leave])
  end

  it "skips the value of a loop that ends only with return or an exception" do
    returned = lambda do |loop_code|
      code = "def first(list)\n  index = 0\n  #{loop_code}\nend\n"
      Ripr::Core::Analyzer.call(code, "lib/port.rb", operators: ["return_nil"]).fetch(:mutants).size
    end
    ["loop do\n return index if index > 3\n index += 1\n end", "loop { index += 1 }", "while true\n return 1\n end",
     "until false\n return 1\n end"].each { |code| expect(returned.call(code)).to eq(0), code }
    ["loop do\n break index if index > 3\n end", "loop do\n list.next\n end", "loop { raise StopIteration }", "list.loop { index }",
     "loop(&list)"].each { |code| expect(returned.call(code)).to eq(1), code }
  end

  it "skips the return value of a call that always raises" do
    code = "def read(x)\n  return x if x\n\n  reject(x)\nend\ndef list(x) = x.reject\n"
    skipped = []
    analysis = Ripr::Core::Analyzer.call(code, "lib/port.rb", operators: ["return_nil"], skipped:, raising_methods: { reject: true })
    expect(analysis.fetch(:mutants).map { |mutant| mutant.fetch(:original) }).to eq(["x.reject"])
    expect(skipped).to eq([["lib/port.rb", 4, 3, "reject never returns"]])
  end
end
