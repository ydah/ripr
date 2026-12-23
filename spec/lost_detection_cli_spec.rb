# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "Lost detection" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def write(directory, source, *assertions)
    File.write(File.join(directory, "lib/sample.rb"), "module Sample\n  def self.adult?(age) = #{source}\nend\n")
    File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
      require "minitest/autorun"
      require "sample"
      class SampleTest < Minitest::Test
        def test_adult
          #{assertions.join("\n    ")}
        end
      end
    RUBY
  end

  def command(directory, reporter)
    arguments = ["--jobs", "1", "--operators", "comparison", "--reporter", reporter]
    output, error, status = Open3.capture3(RbConfig.ruby, executable, *arguments, chdir: directory)
    expect(status).to be_success, error
    output.force_encoding(Encoding::UTF_8)
  end

  def lost(directory)
    JSON.parse(command(directory, "agent-v2")).fetch("gaps").to_h { |gap| gap.values_at("mutated", "previously_killed_by") }
  end

  it "names the test that detected a surviving mutation until the method changes" do
    Dir.mktmpdir("ripr-lost-detection") do |directory|
      %w[lib test].each { |name| Dir.mkdir(File.join(directory, name)) }
      boundary = "assert Sample.adult?(18)"
      write(directory, "age >= 18", boundary, "assert Sample.adult?(30)")
      expect(lost(directory)).to be_empty

      write(directory, "age >= 18", "assert Sample.adult?(30)")
      expect(lost(directory)).to eq("age > 18" => "SampleTest#test_adult")
      expect(lost(directory)).to eq("age > 18" => "SampleTest#test_adult")
      note = "SampleTest#test_adult detected this mutation before, and the method has not changed"
      expect(command(directory, "text")).to include(note)
      expect(command(directory, "github")).to include(note)
      expect(JSON.parse(command(directory, "agent")).fetch("gaps").flat_map(&:keys)).not_to include("previously_killed_by")

      write(directory, "age >= 19", "assert Sample.adult?(30)")
      expect(lost(directory)).to eq("age > 19" => nil)
    end
  end
end
