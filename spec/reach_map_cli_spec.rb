# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "prism"
require "rbconfig"
require "tmpdir"

RSpec.describe "ripr reach-map" do
  let(:executable) { File.expand_path("../exe/ripr", __dir__) }
  let(:source) do
    <<~RUBY
      module Sample
        def self.startup = 7
        START = startup
        def self.positive? = 1 > 0
        def self.calculate = 1 + 2
        def self.unused = false
      end
    RUBY
  end
  let(:test_code) do
    <<~RUBY
      require "minitest/autorun"
      require "sample"
      class SampleTest < Minitest::Test
        def test_calculate = assert_equal(3, Sample.calculate)
        def test_positive = assert(Sample.positive?)
      end
    RUBY
  end

  def git(directory, *arguments)
    output, error, status = Open3.capture3("git", "-C", directory, *arguments)
    raise error unless status.success?

    output.strip
  end

  def with_project(files = { "lib/sample.rb" => source, "test/sample_test.rb" => test_code })
    Dir.mktmpdir("ripr-reach-map") do |directory|
      files.each do |name, contents|
        path = File.join(directory, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, contents)
      end
      git(directory, "init", "-q")
      git(directory, "add", ".")
      git(directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture")
      yield directory
    end
  end

  def capture(directory, *arguments, command: "reach-map", loader: nil, environment: {}, ruby_args: [])
    env = { "RIPR_LOADER" => loader, "REACH_MAP_TEST_SECRET" => "fixture-input" }.merge(environment)
    Open3.capture3(env, RbConfig.ruby, *ruby_args, executable, command, *arguments, chdir: directory)
  end

  def artifact(directory)
    File.join(directory, ".ripr/reach-map.json")
  end

  [nil, "require"].each do |loader|
    it "records the full baseline with the #{loader || 'default'} loader" do
      with_project do |directory|
        output, error, status = capture(directory, loader: loader)
        expect(status.exitstatus).to eq(0), error
        expect(output).to include("Wrote .ripr/reach-map.json")
        expect(File).to exist(artifact(directory))
        raw = File.read(artifact(directory))
        map = JSON.parse(raw)
        expect(map).to include("version" => 4, "base" => git(directory, "rev-parse", "HEAD"), "framework" => "minitest",
                               "opaque_load" => false, "opaque_tests" => [])
        expect(map.fetch("runtime")).to include(
          "ruby" => RUBY_DESCRIPTION, "platform" => RUBY_PLATFORM, "prism" => Prism::VERSION, "ripr" => Ripr::VERSION,
          "environment_hash" => a_string_matching(/\A[0-9a-f]{64}\z/), "loader" => loader || "load_iseq", "reach_observer" => 15
        )
        expect(raw).not_to include(directory, "fixture-input")
        expect(map.fetch("tests")).to eq(
          "SampleTest#test_calculate" => { "file" => "test/sample_test.rb", "line" => 4 },
          "SampleTest#test_positive" => { "file" => "test/sample_test.rb", "line" => 5 }
        )
        expect(map.fetch("test_order")).to eq(%w[SampleTest#test_calculate SampleTest#test_positive])
        expect(map.fetch("test_load_order")).to eq(["test/sample_test.rb"])
        expect(map.fetch("test_files")).to eq("test/sample_test.rb" => Digest::SHA256.hexdigest(test_code))
        expect(map.fetch("sources")).to eq("lib/sample.rb" => Digest::SHA256.hexdigest(source))
        expect(map.fetch("structure_hash")).to match(/\A[0-9a-f]{64}\z/)
        methods = map.fetch("method_hashes").keys.map { |key| key.split(":").last }
        expect(methods).to contain_exactly("startup", "positive?", "calculate", "unused")
        expect(map.fetch("reach").transform_keys { |key| key.split(":").last }).to eq(
          "positive?" => ["SampleTest#test_positive"], "calculate" => ["SampleTest#test_calculate"]
        )
        expect(map.fetch("unattributed").map { |key| key.split(":").last }).to eq(["startup"])
        expect(File).not_to exist(File.join(directory, ".ripr/snapshot.json"))
      end
    end
  end

  it "rejects missing or unparseable project sources before loading tests" do
    {
      {} => "no source files match include: lib/**/*.rb",
      { "lib/sample.rb" => "def incomplete(" } => "reach-map requires parseable project Ruby files"
    }.each do |sources, message|
      with_project(sources.merge("test/sample_test.rb" => 'raise "loaded tests"')) do |directory|
        _, error, status = capture(directory)
        expect(status.exitstatus).to eq(1)
        expect(error).to include(message)
        expect(File).not_to exist(artifact(directory))
      end
    end
  end

  it "honors a higher timeout base when recording a reach map" do
    clock = <<~RUBY
      Process.singleton_class.prepend(Module.new do
        def clock_gettime(clock, *)
          value = super
          clock == Process::CLOCK_MONOTONIC ? value * Integer(ENV.fetch("RIPR_TEST_CLOCK_SCALE", "10000"), 10) : value
        end
      end)
    RUBY
    slow_tests = test_code.sub("assert_equal(3, Sample.calculate)", "(sleep 0.2; assert_equal(3, Sample.calculate))")
    with_project("clock.rb" => clock, "lib/sample.rb" => source, "test/sample_test.rb" => slow_tests) do |directory|
      ruby_args = ["-r", File.join(directory, "clock.rb")]
      _, error, status = capture(directory, ruby_args: ruby_args)
      expect(status.exitstatus).to eq(4)
      expect(error).to include("baseline failed: timeout")
      expect(File).not_to exist(artifact(directory))

      environment = { "RIPR_TEST_CLOCK_SCALE" => "10" }
      _, error, status = capture(directory, "--timeout-base", "50", ruby_args: ruby_args, environment: environment)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(File.read(artifact(directory))).fetch("tests").keys).to eq(%w[SampleTest#test_calculate SampleTest#test_positive])
      File.unlink(artifact(directory))

      _, error, status = capture(directory, "--timeout-base", "50000000", ruby_args: ruby_args)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(File.read(artifact(directory))).fetch("tests").keys).to eq(%w[SampleTest#test_calculate SampleTest#test_positive])
    end
  end

  it "records RSpec group hook reach without assigning it to the example" do
    spec = <<~RUBY
      require "sample"
      RSpec.describe Sample do
        before(:context) { Sample.calculate }
        it("is positive") { expect(Sample.positive?).to be(true) }
      end
    RUBY
    with_project("lib/sample.rb" => source, "spec/sample_spec.rb" => spec, "spec/support/config.rb" => "# suite input\n") do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      expect(File).to exist(artifact(directory))
      map = JSON.parse(File.read(artifact(directory)))
      expect(map.fetch("unattributed").map { |key| key.split(":").last }).to contain_exactly("startup", "calculate")
      expect(map.fetch("reach").transform_keys { |key| key.split(":").last }).to eq("positive?" => ["./spec/sample_spec.rb[1:1]"])
      expect(map.fetch("test_load_order")).to eq(["spec/sample_spec.rb"])
      expect(map.fetch("test_files")).to include("spec/support/config.rb" => Digest::SHA256.hexdigest("# suite input\n"))
    end
  end

  it "records unresolved calls and named methods that can return a closure" do
    dynamic_source = source.sub("def self.unused = false", <<~RUBY.chomp)
      def self.deferred = -> { 3 }
      define_singleton_method(:dynamic) { 3 }
    RUBY
    tests = test_code.sub("Sample.calculate)", "Sample.deferred.call + Sample.dynamic - 3)")
    with_project("lib/sample.rb" => dynamic_source, "test/sample_test.rb" => tests) do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      map = JSON.parse(File.read(artifact(directory)))
      expect(map).to include("opaque_load" => true, "unresolved_files" => ["lib/sample.rb"])
      expect(map.fetch("deferred_methods").map { |key| key.split(":").last }).to eq(["deferred"])
    end
  end

  it "marks runtime source inspection and tracing as opaque only for the tests that use them" do
    application = source.sub("def self.unused = false", "def self.enable = true")
    tests = <<~RUBY
      require "minitest/autorun"
      require "sample"
      class SampleTest < Minitest::Test
        def test_inspection
          instruction = RubyVM::InstructionSequence.of(Sample.method(:calculate))
          assert_instance_of RubyVM::InstructionSequence, instruction
        end

        def test_prism_inspection
          assert Prism.parse_file("lib/sample.rb").success?
        end

        def test_trace_point
          TracePoint.new(:call) {}.enable { assert(Sample.positive?) }
        end

        def test_trace_function
          Thread.current.set_trace_func(nil)
          assert_equal 3, Sample.calculate
        end

        def test_application_enable
          assert Sample.enable
        end
      end
    RUBY
    with_project("lib/sample.rb" => application, "test/sample_test.rb" => tests) do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      map = JSON.parse(File.read(artifact(directory)))
      opaque = %w[test_inspection test_prism_inspection test_trace_function test_trace_point]
      expect(map).to include("opaque_load" => false, "opaque_tests" => opaque.map { |name| "SampleTest##{name}" })
      expect(map.fetch("reach").transform_keys { |key| key.split(":").last }).to include("enable" => ["SampleTest#test_application_enable"])
    end
  end

  it "attributes the file reads of a thread to the test that started it and to the test that runs meanwhile" do
    tests = <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/sample"

      class SampleTest < Minitest::Test
        i_suck_and_my_tests_are_order_dependent!

        def test_a_thread = Thread.new { File.read(".ripr/input") }.join
        def test_b_nested = Thread.new { Thread.start { File.read(".ripr/input") }.join }.join
        def test_c_pure = assert_equal(3, Sample.calculate)

        def test_d_starts
          started = Queue.new
          $gate = Queue.new
          $reader = Thread.new { started << true; $gate.pop; File.read(".ripr/input") }
          started.pop
        end

        def test_e_meanwhile
          $gate << true
          $reader.join
        end

        def test_f_after = assert_equal(3, Sample.calculate)
      end
    RUBY
    with_project("lib/sample.rb" => source, "test/sample_test.rb" => tests) do |directory|
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      File.write(File.join(directory, ".ripr/input"), "input")
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(File.read(artifact(directory)))).to include(
        "opaque_load" => false,
        "opaque_tests" => %w[a_thread b_nested d_starts e_meanwhile].map { |name| "SampleTest#test_#{name}" }
      )
    end
  end

  it "runs a test that enables an execution tracer again in each shard" do
    tests = test_code.sub("assert_equal(3, Sample.calculate)", "TracePoint.new(:call) {}.enable { assert_equal(3, Sample.calculate) }")
    with_project("lib/sample.rb" => source, "test/sample_test.rb" => tests) do |directory|
      _, error, status = capture(directory, "2", command: "shard-plan")
      expect(status.exitstatus).to eq(0), error
      plan = JSON.parse(File.read(File.join(directory, ".ripr/shard-plan.json")))
      expect(plan.dig("identity", "opaque_replay", "outcomes")).to eq("SampleTest#test_calculate" => "passed")
      _, error, status = capture(directory, "1/2", command: "--shard")
      expect(status.exitstatus).to eq(0), error
    end
  end

  it "ignores its own tracing setup when ripr is inside the project" do
    program = <<~RUBY
      require "ripr/config"
      require "ripr/runtime"
      require "ripr/engine/reach_map"

      sources = { "lib/ripr/version.rb" => File.read("lib/ripr/version.rb") }
      config = Ripr::Config.load
      ordinary = Ripr::Engine::ReachMap.new(sources, config)
      traced = Ripr::Engine::ReachMap.new(sources, config)
      value = ordinary.capture(methods: false) { 23 }
      traced.capture(methods: false) { TracePoint.new(:call) {}.enable {} }
      puts JSON.generate([value, ordinary.observations.fetch("opaque_load"), traced.observations.fetch("opaque_load")])
    RUBY
    root = File.expand_path("..", __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-e", program, chdir: root)
    expect(status.exitstatus).to eq(0), error
    expect(JSON.parse(output)).to eq([23, false, true])
  end

  it "reruns the full baseline when an external helper's load-time input changes" do
    Dir.mktmpdir("ripr-external-reader") do |temporary|
      directory = File.realpath(temporary)
      helper = File.join(directory, "reader.rb")
      File.write(helper, <<~RUBY)
        module ExternalReader
          def self.read(path, depth)
            return File.read(path) if depth.zero?

            read(path, depth - 1)
          end
        end
      RUBY
      link = File.join(directory, "linked-reader.rb")
      File.symlink(helper, link)
      tests = "require #{link.dump}\nFLAG = ExternalReader.read('flag.txt', 20)\n#{test_code}"
      files = { ".gitignore" => "/.ripr/\n/flag.txt\n", "flag.txt" => "first", "lib/sample.rb" => source,
                "test/sample_test.rb" => tests }
      with_project(files) do |project|
        _, error, status = capture(project)
        expect(status).to be_success, error
        base = git(project, "rev-parse", "HEAD")
        File.write(File.join(project, "lib/sample.rb"), source.sub("1 + 2", "2 + 1"))
        flags = ["--since", base, "--reach-map", artifact(project), "--reporter", "agent", "--jobs", "1"]

        output, error, status = capture(project, *flags, command: "run")
        expect(status).to be_success, error
        expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(1)

        File.write(File.join(project, "flag.txt"), "second")
        output, error, status = capture(project, *flags, command: "run")
        expect(status).to be_success, error
        expect(error).to include("reach-map fallback: test discovery or load-time reach changed")
        expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(2)
      end
    end
  end

  it "runs the full baseline for a reach map recorded by an older observer" do
    with_project(".gitignore" => "/.ripr/\n", "lib/sample.rb" => source, "test/sample_test.rb" => test_code) do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      map = JSON.parse(File.read(artifact(directory)))
      map.fetch("runtime")["reach_observer"] = 14
      File.write(artifact(directory), JSON.generate(map))
      File.write(File.join(directory, "lib/sample.rb"), source.sub("1 + 2", "2 + 1"))

      output, error, status = capture(directory, "--since", map.fetch("base"), "--reach-map", artifact(directory),
                                      "--reporter", "agent", "--jobs", "1", command: "run")
      expect(status.exitstatus).to eq(0), error
      expect(error).to include("reach-map fallback: project structure or boot inputs changed")
      expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(2)
    end
  end

  it "fingerprints explicit boot files and changes to boot directory reads" do
    boot = "Dir['generated/*.txt']\n"
    files = { ".gitignore" => "/generated/\n", "boot.rb" => boot,
              "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
    with_project(files) do |directory|
      boot_path = File.realpath(File.join(directory, "boot.rb"))
      _, error, status = capture(directory, "--boot", boot_path)
      expect(status.exitstatus).to eq(0), error
      first = JSON.parse(File.read(artifact(directory)))
      expect(first.fetch("boot_inputs")).to include("boot.rb" => Digest::SHA256.hexdigest(boot))
      expect(first.fetch("settings").fetch("boot")).to eq("boot.rb")
      expect(first.fetch("opaque_load")).to be(false)

      generated = File.join(directory, "generated")
      FileUtils.mkdir_p(generated)
      File.write(File.join(generated, "input.txt"), "input\n")
      _, error, status = capture(directory, "--boot", boot_path)
      expect(status.exitstatus).to eq(0), error
      second = JSON.parse(File.read(artifact(directory)))
      expect(second).to include("base" => first.fetch("base"), "opaque_load" => false)
      expect(second.fetch("load_reads")).not_to eq(first.fetch("load_reads"))
    end
  end

  it "records the files that a boot glob gives to a block before the block changes them" do
    files = { ".gitignore" => "/generated/\n", "boot.rb" => "Dir.glob('generated/*') { |path| File.delete(path) }\n",
              "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
    with_project(files) do |directory|
      FileUtils.mkdir_p(File.join(directory, "generated"))
      reads = [%w[one.txt], %w[one.txt], %w[two.txt]].map do |names|
        names.each { |name| File.write(File.join(directory, "generated", name), "") }
        _, error, status = capture(directory, "--boot", "boot.rb")
        expect(status.exitstatus).to eq(0), error
        map = JSON.parse(File.read(artifact(directory)))
        expect(map.fetch("opaque_load")).to be(false)
        map.fetch("load_reads")
      end
      expect(reads[1]).to eq(reads[0])
      expect(reads[2]).not_to eq(reads[0])
    end
  end

  it "marks boot reads that return file metadata as opaque" do
    with_project("boot.rb" => "File.stat('lib/sample.rb')\n", "lib/sample.rb" => source, "test/sample_test.rb" => test_code) do |directory|
      _, error, status = capture(directory, "--boot", "boot.rb")
      expect(status.exitstatus).to eq(0), error
      expect(error).to match(/this map cannot select tests, .+: File\.stat at boot\.rb:1$/)
      expect(JSON.parse(File.read(artifact(directory))).fetch("opaque_load")).to be(true)
    end
  end

  {
    "yields too many matches" => "Dir.glob(['input.txt'] * 1_025) { break ['value'] }",
    "returns too many matches" => "Dir.glob(['input.txt'] * 1_025)"
  }.each do |operation, glob|
    it "marks a boot glob that #{operation} as opaque" do
      files = { "boot.rb" => "#{glob}\n", "input.txt" => "", "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
      with_project(files) do |directory|
        _, error, status = capture(directory, "--boot", "boot.rb")
        expect(status.exitstatus).to eq(0), error
        expect(JSON.parse(File.read(artifact(directory))).fetch("opaque_load")).to be(true)
      end
    end
  end

  it "attributes runtime directory reads on the recording thread" do
    tests = <<~RUBY
      require "minitest/autorun"
      require "sample"
      class SampleTest < Minitest::Test
        def test_calculate
          assert_equal(["input.txt"], Dir["input.*"])
          assert_equal(3, Sample.calculate)
        end

        def test_positive
          assert_equal(["input.txt"], Thread.new { Dir["input.*"] }.value)
          assert(Sample.positive?)
        end
      end
    RUBY
    with_project("lib/sample.rb" => source, "test/sample_test.rb" => tests, "input.txt" => "") do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      map = JSON.parse(File.read(artifact(directory)))
      expect(map).to include("opaque_load" => false, "opaque_tests" => ["SampleTest#test_calculate"])
      expect(map.fetch("reach").transform_keys { |key| key.split(":").last }).to eq(
        "positive?" => ["SampleTest#test_positive"], "calculate" => ["SampleTest#test_calculate"]
      )
    end
  end

  it "stops recording directory reads when capture ends" do
    listing = "module Listing; def self.files(pattern) = Dir.glob(pattern); end\n"
    files = { "lib/listing.rb" => listing, "first.txt" => "", "second.txt" => "" }
    with_project(files) do |directory|
      script = <<~RUBY
        require_relative "lib/listing"
        sources = { "lib/listing.rb" => File.read("lib/listing.rb") }
        observer = Ripr::Engine::ReachMap.new(sources, Ripr::Config.load({}))
        before = observer.observations.fetch("load_reads")
        observer.capture { Listing.files("first.*") }
        captured = observer.observations.fetch("load_reads")
        Listing.files("second.*")
        puts JSON.generate([before, captured, observer.observations.fetch("load_reads")])
      RUBY
      lib = File.expand_path("../lib", __dir__)
      output, error, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-rripr/config", "-rripr/runtime", "-rripr/engine/reach_map",
                                             "-e", script, chdir: directory)
      expect(status).to be_success, error
      before, captured, after = JSON.parse(output)
      expect(captured).not_to eq(before)
      expect(after).to eq(captured)
    end
  end

  it "fingerprints scalar boot reads without publishing their contents" do
    boot = <<~RUBY
      raise unless File.size?('empty.txt').nil?
      raise unless File.file?('input.txt')
      raise if File.exist?('missing.txt')
      raise unless File.size('input.txt') == 16
      raise unless File.binread('input.txt') == 'load-only-secret'
      raise unless Dir['input.*'] == ['input.txt']
    RUBY
    files = { "boot.rb" => boot, "input.txt" => "load-only-secret", "empty.txt" => "",
              "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
    with_project(files) do |directory|
      _, error, status = capture(directory, "--boot", "boot.rb")
      expect(status.exitstatus).to eq(0), error
      raw = File.read(artifact(directory))
      map = JSON.parse(raw)
      expect(map.fetch("opaque_load")).to be(false)
      expect(map.fetch("load_reads")).to match(/\A[0-9a-f]{64}\z/)
      expect(map.fetch("load_reads")).not_to eq(Digest::SHA256.hexdigest(""))
      expect(raw).not_to include("load-only-secret")
    end
  end

  [2 * 1024 * 1024, (2 * 1024 * 1024) + 1].each do |bytes|
    it "#{bytes == 2 * 1024 * 1024 ? 'fingerprints' : 'marks opaque'} a boot read returning #{bytes} bytes" do
      files = { "boot.rb" => "File.binread('input.txt')\n", "input.txt" => "x" * bytes,
                "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
      with_project(files) do |directory|
        _, error, status = capture(directory, "--boot", "boot.rb")
        expect(status.exitstatus).to eq(0), error
        expect(JSON.parse(File.read(artifact(directory))).fetch("opaque_load")).to eq(bytes > 2 * 1024 * 1024)
      end
    end
  end

  { "1024 short lines" => ["x\n" * 1024, false], "1025 short lines" => ["x\n" * 1025, true],
    "a 4096-byte line" => ["x" * 4096, false], "a 4097-byte line" => ["x" * 4097, true] }.each do |name, (input, opaque)|
    it "#{opaque ? 'marks opaque' : 'fingerprints'} a boot read returning #{name}" do
      files = { "boot.rb" => "File.readlines('input.txt')\n", "input.txt" => input,
                "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
      with_project(files) do |directory|
        _, error, status = capture(directory, "--boot", "boot.rb")
        expect(status.exitstatus).to eq(0), error
        expect(JSON.parse(File.read(artifact(directory))).fetch("opaque_load")).to eq(opaque)
      end
    end
  end

  it "marks a boot with more than 100,000 file observations opaque" do
    files = { "boot.rb" => "100_001.times { File.exist?('missing.txt') }\n",
              "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
    with_project(files) do |directory|
      _, error, status = capture(directory, "--boot", "boot.rb")
      expect(status.exitstatus).to eq(0), error
      expect(JSON.parse(File.read(artifact(directory))).fetch("opaque_load")).to be(true)
    end
  end

  { 7 => false, 9 => true }.each do |reads, opaque|
    it "#{opaque ? 'marks opaque' : 'fingerprints'} a boot that reads #{reads * 2} MiB in bounded chunks" do
      files = { "boot.rb" => "#{reads}.times { File.binread('input.txt') }\n", "input.txt" => "x" * (2 * 1024 * 1024),
                "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
      with_project(files) do |directory|
        _, error, status = capture(directory, "--boot", "boot.rb")
        expect(status.exitstatus).to eq(0), error
        expect(JSON.parse(File.read(artifact(directory))).fetch("opaque_load")).to eq(opaque)
      end
    end
  end

  [["test/fixtures/input.txt", "r", true], ["spec/fixtures/input.txt", "r", true],
   ["test/input.txt", "r", false], ["test/fixtures/link.txt", "r", false],
   ["test/fixtures/input.txt", "r+", false]].product([false, true]).each do |(path, mode, trusted), block|
    it "#{trusted ? 'trusts' : 'marks opaque'} a test reading #{path} through #{block ? 'a block' : 'an open file'} in #{mode} mode" do
      open_file = "File.open(File.expand_path(#{path.inspect}), #{mode.inspect})"
      read = if block then "content = #{open_file} { |file| file.read }"
             else "file = #{open_file}\n    content = file.read\n    file.close"
             end
      tests = test_code.sub("def test_calculate = assert_equal(3, Sample.calculate)", <<~RUBY.chomp)
        def test_calculate
          #{read}
          assert_equal("fixture\\n", content)
          assert_equal(3, Sample.calculate)
        end
      RUBY
      files = { "lib/sample.rb" => source, "test/sample_test.rb" => tests, "test/input.txt" => "fixture\n" }
      files[path] = "fixture\n" unless path.end_with?("/link.txt")
      with_project(files) do |directory|
        if path.end_with?("/link.txt")
          FileUtils.mkdir_p(File.join(directory, "test/fixtures"))
          File.symlink("../input.txt", File.join(directory, path))
          git(directory, "add", path)
          git(directory, "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture link")
        end
        _, error, status = capture(directory)
        expect(status.exitstatus).to eq(0), error
        map = JSON.parse(File.read(artifact(directory)))
        expect(map.fetch("opaque_load")).to be(false)
        expect(map.fetch("opaque_tests")).to eq(trusted ? [] : ["SampleTest#test_calculate"])
        expect(map.fetch("test_files")).to include(path => Digest::SHA256.hexdigest("fixture\n"))
      end
    end
  end

  it "records a temporary write through an open fixture file as opaque" do
    tests = test_code.sub("def test_calculate = assert_equal(3, Sample.calculate)", <<~RUBY.chomp)
      def test_calculate
        path = File.expand_path("test/fixtures/input.txt")
        file = File.open(path, "r+")
        file.write("change!\\n")
        file.rewind
        assert_equal("change!\\n", file.read)
        file.rewind
        file.write("fixture\\n")
        file.close
        assert_equal(3, Sample.calculate)
      end
    RUBY
    with_project("lib/sample.rb" => source, "test/sample_test.rb" => tests, "test/fixtures/input.txt" => "fixture\n") do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(0), error
      map = JSON.parse(File.read(artifact(directory)))
      expect(map.fetch("opaque_tests")).to include("SampleTest#test_calculate")
    end
  end

  it "fingerprints RSpec options outside the project without exposing their path" do
    Dir.mktmpdir("ripr-reach-rspec-config") do |config|
      options = File.join(config, "rspec", "options")
      FileUtils.mkdir_p(File.dirname(options))
      File.write(options, "# suite options\n")
      with_project do |directory|
        _, error, status = capture(directory, environment: { "XDG_CONFIG_HOME" => config })
        expect(status.exitstatus).to eq(0), error
        raw = File.read(artifact(directory))
        expect(raw).not_to include(config)
        expect(JSON.parse(raw).fetch("external_inputs")).to include(
          Digest::SHA256.hexdigest(options) => Digest::SHA256.file(options).hexdigest
        )
      end
    end
  end

  it "fingerprints both default RSpec settings files under the home directory" do
    Dir.mktmpdir("ripr-reach-home") do |home|
      settings = {
        File.join(home, ".rspec") => "# home options\n",
        File.join(home, ".config/rspec/options") => "# default XDG options\n"
      }
      settings.each do |path, content|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
      end

      with_project do |directory|
        _, error, status = capture(directory, environment: { "HOME" => home, "XDG_CONFIG_HOME" => nil })
        expect(status.exitstatus).to eq(0), error
        raw = File.read(artifact(directory))
        fingerprints = settings.to_h { |path, content| [Digest::SHA256.hexdigest(path), Digest::SHA256.hexdigest(content)] }
        expect(JSON.parse(raw).fetch("external_inputs")).to include(fingerprints)
        expect(raw).not_to include(home, "home options", "default XDG options")
      end
    end
  end

  it "preserves an existing reach map outside a symlinked output directory" do
    files = { ".gitignore" => "/.ripr\n", "lib/sample.rb" => source, "test/sample_test.rb" => test_code }
    Dir.mktmpdir("ripr-reach-output") do |output|
      outside = File.join(output, "reach-map.json")
      File.write(outside, "existing reach map")
      with_project(files) do |directory|
        File.symlink(output, File.dirname(artifact(directory)))
        _, error, status = capture(directory)
        expect(status.exitstatus).to eq(1), error
        expect(error).to include("reach-map requires .ripr inside the Git worktree")
        expect(File.binread(outside)).to eq("existing reach map")
      end
    end
  end

  it "does not publish failed baseline results" do
    tests = test_code.sub("3, Sample.calculate", "9, Sample.calculate")
    with_project("lib/sample.rb" => source, "test/sample_test.rb" => tests) do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(4), error
      expect(error).to include("baseline failed")
      expect(File).not_to exist(artifact(directory))
    end
  end

  it "preserves the previous reach map when an ignored boot input changes during capture" do
    tests = test_code.sub(/^end$/, <<~RUBY.chomp)
        def setup
          File.write(".env.local", "changed") if ENV["RIPR_TEST_CHANGE_BOOT_INPUT"] == "1"
        end
      end
    RUBY
    files = { ".gitignore" => "/.ripr/\n/.env.local\n", ".env.local" => "original",
              "lib/sample.rb" => source, "test/sample_test.rb" => tests }
    with_project(files) do |directory|
      _, error, status = capture(directory, environment: { "RIPR_TEST_CHANGE_BOOT_INPUT" => "0" })
      expect(status).to be_success, error
      previous = File.binread(artifact(directory))
      expect(JSON.parse(previous).fetch("boot_inputs")).to include(".env.local" => Digest::SHA256.hexdigest("original"))

      _, error, status = capture(directory, environment: { "RIPR_TEST_CHANGE_BOOT_INPUT" => "1" })
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("project inputs changed during reach-map capture")
      expect(File.read(File.join(directory, ".env.local"))).to eq("changed")
      expect(git(directory, "status", "--porcelain")).to be_empty
      expect(File.binread(artifact(directory))).to eq(previous)
    end
  end

  [%i[setup project], %i[baseline project], %i[baseline external]].each do |phase, scope|
    origin = scope == :project ? "a project" : "an external"
    it "preserves a reach map when #{origin} Ruby dependency is rewritten after loading during #{phase}" do
      Dir.mktmpdir("ripr-reach-map-rewrite") do |outside|
        helper = scope == :project ? "../.ripr/support.rb" : File.join(outside, "support.rb")
        load_helper = "require_relative #{helper.dump}"
        tests = <<~RUBY
          require "minitest/autorun"
          require "sample"
          #{load_helper if phase == :setup}

          class SampleTest < Minitest::Test
            def test_calculate = assert_equal(3, Sample.calculate)

            def test_positive
              #{load_helper if phase == :baseline}
              assert Sample.positive? if REACH_TEST_DEPENDENCY
            end
          end
        RUBY
        files = { ".gitignore" => "/.ripr/\n", "lib/sample.rb" => source, "test/sample_test.rb" => tests }
        with_project(files) do |directory|
          FileUtils.mkdir_p(File.join(directory, ".ripr"))
          test = File.realpath(File.join(directory, "test/sample_test.rb"))
          path = File.expand_path(helper, File.dirname(test))
          before = "REACH_TEST_DEPENDENCY = false\n"
          after = "REACH_TEST_DEPENDENCY = true\n"
          File.write(path, before)
          _, error, status = capture(directory)
          expect(status).to be_success, error
          previous = File.binread(artifact(directory))

          hook = File.join(outside, "edit.rb")
          watch = if phase == :setup
                    "TracePoint.new(:end) { |event| edit.call if event.path == #{test.dump} }.enable"
                  else
                    <<~RUBY
                      require "minitest"
                      TracePoint.new(:return) do |event|
                        edit.call if event.self.name == "test_positive"
                      end.enable(target: Minitest::Test.instance_method(:run))
                    RUBY
                  end
          File.write(hook, "edit = -> { File.binwrite(#{path.dump}, #{after.dump}) }\n#{watch}")
          _, error, status = capture(directory, ruby_args: ["-r", hook])
          expect(File.binread(path)).to eq(after)
          expect(status.exitstatus).to eq(4), error
          expect(error).to include("Ruby dependencies changed during reach-map capture")
          expect(File.binread(artifact(directory))).to eq(previous)
        end
      end
    end
  end

  it "does not publish a baseline if tracked inputs change while tests run" do
    setup = test_code.sub("def test_calculate =", "def setup = File.write('config/input', 'changed')\n  def test_calculate =")
    with_project("lib/sample.rb" => source, "test/sample_test.rb" => setup, "config/input" => "initial") do |directory|
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("clean Git worktree")
      expect(File).not_to exist(artifact(directory))
    end
  end

  it "preserves the previous artifact when the clean Git HEAD advances during capture" do
    tests = test_code.sub(/^end$/, <<~RUBY.chomp)
        def test_advance_head
          if ENV["RIPR_TEST_ADVANCE_HEAD"] == "1"
            system("git", "-c", "maintenance.auto=false", "commit", "--allow-empty", "-qm", "advance HEAD", exception: true)
          end
        end
      end
    RUBY
    files = { ".gitignore" => "/.ripr/\n", "lib/sample.rb" => source, "test/sample_test.rb" => tests }
    with_project(files) do |directory|
      git(directory, "config", "user.name", "Ripr Test")
      git(directory, "config", "user.email", "test@example.test")
      _, error, status = capture(directory, environment: { "RIPR_TEST_ADVANCE_HEAD" => "0" })
      expect(status.exitstatus).to eq(0), error
      previous = File.binread(artifact(directory))
      head = git(directory, "rev-parse", "HEAD")

      _, error, status = capture(directory, environment: { "RIPR_TEST_ADVANCE_HEAD" => "1" })

      expect(status.exitstatus).to eq(1), error
      expect(error).to include("Git HEAD changed during reach-map capture")
      expect(git(directory, "rev-parse", "HEAD^")).to eq(head)
      expect(git(directory, "status", "--porcelain")).to be_empty
      expect(File.binread(artifact(directory))).to eq(previous)
    end
  end

  it "preserves the previous artifact when a custom RSpec order omits a discovered example" do
    spec = <<~RUBY
      require "sample"

      RSpec.configure do |config|
        config.register_ordering(:fixture_order) do |examples|
          ENV["RIPR_TEST_SHORT_ORDER"] == "1" ? examples.take(1) : examples
        end
      end

      RSpec.describe Sample, order: :fixture_order do
        it("calculates") { expect(Sample.calculate).to eq(3) }
        it("checks positivity") { expect(Sample.positive?).to be(true) }
      end
    RUBY
    files = { ".gitignore" => "/.ripr/\n", "lib/sample.rb" => source, "spec/sample_spec.rb" => spec }
    with_project(files) do |directory|
      _, error, status = capture(directory, environment: { "RIPR_TEST_SHORT_ORDER" => "0" })
      expect(status.exitstatus).to eq(0), error
      previous = File.binread(artifact(directory))
      expect(JSON.parse(previous).fetch("tests").size).to eq(2)

      _, error, status = capture(directory, environment: { "RIPR_TEST_SHORT_ORDER" => "1" })

      expect(status.exitstatus).to eq(4), error
      expect(error).to include("reach-map requires a complete baseline")
      expect(File.binread(artifact(directory))).to eq(previous)
    end
  end

  it "requires a clean Git worktree and rejects partial run arguments" do
    with_project do |directory|
      [["--since", "HEAD"], ["--only", "sample"], ["--dry-run"]].each do |arguments|
        _, error, status = capture(directory, *arguments)
        expect(status.exitstatus).to eq(1), error
        expect(error).to include("reach-map requires a complete baseline")
      end
      File.write(File.join(directory, "lib/sample.rb"), source.sub("1 > 0", "1 < 0"))
      _, error, status = capture(directory)
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("clean Git worktree")
      expect(File).not_to exist(artifact(directory))
    end
  end

  it "preserves an existing artifact if an ignored configured test file changes during execution" do
    tests = test_code.sub("def test_calculate =", "def setup = File.write('cases/another.rb', 'changed')\n  def test_calculate =")
    files = { ".gitignore" => "/cases/another.rb\n", "lib/sample.rb" => source, "cases/sample.rb" => tests }
    with_project(files) do |directory|
      File.write(File.join(directory, "cases/another.rb"), "# Initial test input\n")
      FileUtils.mkdir_p(File.dirname(artifact(directory)))
      File.write(artifact(directory), "existing map")
      _, error, status = capture(directory, "--tests", "cases/*.rb")
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("project inputs changed")
      expect(File.read(artifact(directory))).to eq("existing map")
    end
  end

  it "replaces the previous reach map from a nested project" do
    files = { "app/lib/sample.rb" => source, "app/test/sample_test.rb" => test_code }
    with_project(files) do |directory|
      app = File.join(directory, "app")
      2.times do
        _, error, status = capture(app)
        expect(status.exitstatus).to eq(0), error
      end
      expect(JSON.parse(File.read(artifact(app)))).to include("base" => git(directory, "rev-parse", "HEAD"), "project_prefix" => "app/")
    end
  end

  it "rejects changes outside a nested project in the same repository" do
    files = { "app/lib/sample.rb" => source, "app/test/sample_test.rb" => test_code, "shared.rb" => "# input\n" }
    with_project(files) do |directory|
      File.write(File.join(directory, "shared.rb"), "# changed\n")
      app = File.join(directory, "app")
      _, error, status = capture(app)
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("clean Git worktree")
      expect(File).not_to exist(artifact(app))
    end
  end

  it "keeps the previous artifact if boot changes the project working directory" do
    files = { "boot.rb" => "Dir.chdir('shadow')\n", "lib/sample.rb" => source,
              "shadow/lib/sample.rb" => source, "shadow/test/sample_test.rb" => test_code }
    with_project(files) do |directory|
      FileUtils.mkdir_p(File.dirname(artifact(directory)))
      File.write(artifact(directory), "existing map")
      _, error, status = capture(directory, "--boot", "boot.rb")
      expect(status.exitstatus).to eq(1), error
      expect(error).to include("working directory changed")
      expect(File.read(artifact(directory))).to eq("existing map")
      expect(File).not_to exist(artifact(File.join(directory, "shadow")))
    end
  end
end
