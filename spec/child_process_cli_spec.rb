# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Tests that start other processes" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def with_project(framework, *tests)
    Dir.mktmpdir("ripr-child-process") do |directory|
      folder = framework == "minitest" ? "test" : "spec"
      %W[lib #{folder}].each { |name| Dir.mkdir(File.join(directory, name)) }
      File.write(File.join(directory, "lib/sample.rb"), "module Sample; def self.adult?(age) = age >= 18; end\n")
      body = tests.each_with_index.map do |code, index|
        framework == "minitest" ? "def test_#{index} = (#{code})" : "it('#{index}') { #{code} }"
      end
      header = framework == "minitest" ? "require 'minitest/autorun'\nclass SampleTest < Minitest::Test" : "RSpec.describe 'Sample' do"
      File.write(File.join(directory, folder, "sample_#{folder}.rb"), "#{header}\n#{body.join("\n")}\nend\n")
      yield directory
    end
  end

  def warnings(directory)
    _, error, status = Open3.capture3(RbConfig.ruby, executable, "--jobs", "1", chdir: directory)
    expect(status.exitstatus).to eq(0), error
    error.lines.grep(/other processes/)
  end

  command = 'system(RbConfig.ruby, "-r", "./lib/sample", "-e", "exit Sample.adult?(18)") or raise'
  forked = 'Process.wait(fork { require "./lib/sample"; Sample.adult?(18) })'

  { "minitest" => "SampleTest#test_1, SampleTest#test_2",
    "rspec" => "./spec/sample_spec.rb[1:2], ./spec/sample_spec.rb[1:3]" }.each do |framework, names|
    it "names the #{framework} tests that can run code that is reported as not reached" do
      with_project(framework, "1", command, forked) do |directory|
        message = "ripr: 2 tests start other processes, where ripr cannot observe your code: #{names}; " \
                  "mutations that only these processes run are reported as not reached\n"
        expect(warnings(directory)).to eq([message])
        # The second run reads the baseline from the cache.
        expect(warnings(directory)).to eq([message])
      end
    end
  end

  it "deletes the temporary files that tests leave" do
    leave = 'require "tempfile"; $files = [Tempfile.new("left"), Dir.mktmpdir("left")]; $files.last.start_with?(Dir.tmpdir) or raise'
    with_project("minitest", "#{leave}; require './lib/sample'; sleep unless Sample.adult?(18)") do |directory|
      temporary = File.join(directory, "tmp")
      Dir.mkdir(temporary)
      output, error, status = Open3.capture3({ "TMPDIR" => temporary }, RbConfig.ruby, executable, "--jobs", "2", "--reporter", "agent",
                                             "--timeout-base", "500", chdir: directory)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(output).fetch("summary").fetch("timeout")).to be_positive
      expect(Dir.children(temporary)).to be_empty
    end
  end

  it "says nothing when tests reach every mutation" do
    with_project("minitest", command, 'require "./lib/sample"; Sample.adult?(18)') do |directory|
      expect(warnings(directory)).to be_empty
    end
  end
end
