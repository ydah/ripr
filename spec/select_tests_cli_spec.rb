# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

RSpec.describe "ripr select-tests" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }

  def write(directory, name, contents)
    path = File.join(directory, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, contents)
  end

  def ripr(directory, *arguments, exit_code: 0)
    output, error, status = Open3.capture3(RbConfig.ruby, executable, *arguments, chdir: directory)
    expect(status.exitstatus).to eq(exit_code), "#{output}#{error}"
    [output.lines(chomp: true), error]
  end

  def with_project
    Dir.mktmpdir("ripr-select-tests") do |directory|
      write(directory, ".gitignore", "/.ripr/\n")
      write(directory, "lib/sample.rb", <<~RUBY)
        module Sample
          LIMIT = 3 # 上限
          def self.sum
            3 + 2
          end

          def self.positive? = 3 >= 2
        end
      RUBY
      %w[sum positive?].each do |name|
        write(directory, "test/#{name.delete('?')}_test.rb", <<~RUBY)
          require "minitest/autorun"
          require "sample"
          class #{name.delete('?').capitalize}Test < Minitest::Test
            def test_value = assert(Sample.#{name})
          end
        RUBY
      end
      git = ["git", "-C", directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test"]
      [%w[init -q], %w[add .], %w[commit -qm base]].each { |arguments| expect(system(*git, *arguments)).to be(true) }
      yield directory
    end
  end

  def edit(directory, before, after)
    path = File.join(directory, "lib/sample.rb")
    File.write(path, File.read(path).sub(before, after))
  end

  it "prints the files whose tests reach a changed method" do
    with_project do |directory|
      ripr(directory, "reach-map")
      edit(directory, "3 + 2", "total = 4\n    total + 2")
      files, error = ripr(directory, "select-tests", "--since", "HEAD")
      expect(files).to eq(["test/sum_test.rb"])
      expect(error).to be_empty

      write(directory, "test/positive_test.rb", File.read(File.join(directory, "test/positive_test.rb")).sub("assert(", "refute_nil("))
      files, = ripr(directory, "select-tests", "--since", "HEAD")
      expect(files).to eq(["test/positive_test.rb", "test/sum_test.rb"])
    end
  end

  it "prints every file with the reason when the map cannot narrow the change" do
    with_project do |directory|
      every = ["test/positive_test.rb", "test/sum_test.rb"]
      edit(directory, "3 + 2", "4 + 2")
      files, error = ripr(directory, "select-tests", "--since", "HEAD")
      expect(files).to eq(every)
      expect(error).to include("selecting every test file: artifact is missing")

      edit(directory, "4 + 2", "3 + 2")
      ripr(directory, "reach-map")
      edit(directory, "LIMIT = 3", "LIMIT = 4")
      files, error = ripr(directory, "select-tests", "--since", "HEAD")
      expect(files).to eq(every)
      expect(error).to include("selecting every test file")

      edit(directory, "LIMIT = 4", "LIMIT = 3")
      git = ["git", "-C", directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test"]
      write(directory, "settings.txt", "1")
      write(directory, "test/sum_test.rb", "SETTING = File.read('settings.txt')\n#{File.read(File.join(directory, 'test/sum_test.rb'))}")
      expect(system(*git, "add", ".") && system(*git, "commit", "-qm", "read a setting")).to be(true)
      ripr(directory, "reach-map")
      edit(directory, "3 + 2", "4 + 2")
      files, error = ripr(directory, "select-tests", "--since", "HEAD")
      expect(files).to eq(every)
      expect(error).to include("can only be checked by loading them")

      _, error = ripr(directory, "select-tests", exit_code: 1)
      expect(error).to include("select-tests requires --since")
    end
  end
end
