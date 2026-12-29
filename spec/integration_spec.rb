# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"

RSpec.describe "test framework adapters" do
  def isolated_adapter(framework, source, body)
    script = <<~RUBY
      require "json"
      require "tmpdir"
      require "ripr/runtime"
      require "ripr/integration/#{framework}"
      Dir.mktmpdir("ripr-adapter") do |dir|
        Dir.chdir(dir) do
          file = File.join(dir, "#{framework == 'minitest' ? 'sample_test' : 'sample_spec'}.rb")
          File.write(file, #{source.dump})
          #{body}
        end
      end
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)
    expect(status.success?).to be(true), stderr
    JSON.parse(stdout)
  end

  let(:minitest_source) do
    <<~RUBY
      require "minitest/autorun"
      class AdapterTest < Minitest::Test
        def setup
          $scopes ||= []
          $scopes << Ripr::R.current_test
        end
        def teardown
          $scopes << Ripr::R.current_test
        end
        def test_pass
          $runs = ($runs || 0) + 1
          assert true
        end
        def test_fail
          flunk "missing assertion"
        end
      end
    RUBY
  end

  let(:rspec_source) do
    <<~RUBY
      require "rspec/autorun"
      RSpec.describe "adapter" do
        before { ($scopes ||= []) << Ripr::R.current_test }
        after { $scopes << Ripr::R.current_test }
        it("passes") { $runs = ($runs || 0) + 1; expect(true).to eq(true) }
        it("fails") { expect(true).to eq(false) }
      end
    RUBY
  end

  it "keeps the diff of a failed Minitest comparison without searching for the diff tool" do
    source = <<~RUBY
      require "minitest/autorun"
      class AdapterTest < Minitest::Test
        def test_long = assert_equal([1] * 20, [2] * 20)
      end
    RUBY
    result = isolated_adapter("minitest", source, <<~RUBY)
      commands = []
      trace = TracePoint.new(:c_call) { |event| commands << event.method_id if %i[` system spawn].include?(event.method_id) }
      outcome = Ripr::Integration::Minitest.new([file]).load.tap(&:prepare_workers).then { |adapter| trace.enable { adapter.run } }
      puts JSON.generate(outcome.fetch("failures").first.merge("commands" => commands))
    RUBY

    expect(result.fetch("message")).to include("--- expected", "-#{[1] * 20}", "+#{[2] * 20}")
    expect(result.fetch("commands")).to eq(["`"])
  end

  it "loads the files of RSpec before the workers start" do
    source = <<~RUBY
      RSpec.describe "matchers and mocks" do
        it "passes" do
          list = instance_double(Array, size: 2)
          allow(list).to receive_messages(first: 1)
          expect([list.size, list.first]).to contain_exactly(a_kind_of(Integer), be_between(1, 2))
          expect(list).to have_received(:size)
        end
        it("fails") { expect([1, 2]).to eq([1, 3]) }
      end
    RUBY
    result = isolated_adapter("rspec", source, <<~RUBY)
      adapter = Ripr::Integration::RSpec.new([file]).load.tap(&:prepare_workers)
      loaded = $LOADED_FEATURES.dup
      outcome = adapter.run
      puts JSON.generate("failures" => outcome.fetch("failures").size, "loaded" => $LOADED_FEATURES - loaded)
    RUBY

    expect(result).to eq("failures" => 1, "loaded" => [])
  end

  it "reports RSpec failures and errors raised outside examples" do
    source = <<~RUBY
      RSpec.describe "failures" do
        after(:context) { raise "outside" }
        it("fails") { expect(1).to eq(2) }
        it("passes") {}
      end
    RUBY
    result = isolated_adapter("rspec", source, <<~RUBY)
      adapter = Ripr::Integration::RSpec.new([file]).load
      failed = adapter.run([adapter.tests.first.fetch("id")])
      passed = adapter.run([adapter.tests.last.fetch("id")])
      puts JSON.generate([failed, passed].map { |outcome| outcome.fetch("failures").map { |failure| failure.fetch("message") } })
    RUBY

    expect(result.first).to eq(["\nexpected: 2\n     got: 1\n\n(compared using ==)\n"])
    expect(result.last).to match([a_string_including("RuntimeError:\n  outside")])
  end

  { "minitest" => "Minitest", "rspec" => "RSpec" }.each do |framework, klass|
    it "loads #{framework} definitions without running or autorun" do
      result = isolated_adapter(framework, public_send("#{framework}_source"), <<~RUBY)
        adapter = Ripr::Integration::#{klass}.new([file], seed: 12)
        adapter.load
        puts JSON.generate([adapter.tests, $runs])
      RUBY
      expect(result[0].size).to eq(2)
      expect(result[0].all? { |test| test.fetch("file").end_with?(".rb") && test.fetch("line").positive? }).to be(true)
      expect(result[1]).to be_nil
    end

    it "runs selected #{framework} tests and covers setup and teardown with the current ID" do
      selector = framework == "minitest" ? 'test["id"].end_with?("#test_pass")' : 'test["id"].end_with?("[1:1]")'
      result = isolated_adapter(framework, public_send("#{framework}_source"), <<~RUBY)
        adapter = Ripr::Integration::#{klass}.new([file], seed: 12).load
        id = adapter.tests.find { |test| #{selector} }.fetch("id")
        result = adapter.run([id])
        puts JSON.generate([result, $scopes, $runs, id, Ripr::R.current_test])
      RUBY
      expect(result[0].fetch("success")).to be(true)
      expect(result[0].fetch("tests").keys).to eq([result[3]])
      expect(result[0].fetch("tests").fetch(result[3]).fetch("duration_ms")).to be >= 0
      expect(result[1]).to eq([result[3], result[3]])
      expect(result[2]).to eq(1)
      expect(result[4]).to be_nil
    end

    it "returns #{framework} failures and honors fail-fast" do
      selector = framework == "minitest" ? 'test["id"].end_with?("#test_fail")' : 'test["id"].end_with?("[1:2]")'
      result = isolated_adapter(framework, public_send("#{framework}_source"), <<~RUBY)
        adapter = Ripr::Integration::#{klass}.new([file], seed: 12).load
        failed_id = adapter.tests.find { |test| #{selector} }.fetch("id")
        ids = [failed_id] + adapter.tests.map { |test| test.fetch("id") }.reject { |id| id == failed_id }
        result = adapter.run(ids, fail_fast: true)
        puts JSON.generate([result, $runs])
      RUBY
      expect(result[0].fetch("success")).to be(false)
      expect(result[0].fetch("failures")).not_to be_empty
      expect(result[0].fetch("tests").size).to eq(1)
      expect(result[1]).to be_nil
    end

    it "rejects unknown #{framework} test IDs and does not treat an empty suite as success" do
      result = isolated_adapter(framework, "", <<~RUBY)
        adapter = Ripr::Integration::#{klass}.new([file], seed: 12).load
        message = begin
          adapter.run(["missing-test"])
          nil
        rescue ArgumentError => error
          error.message
        end
        puts JSON.generate([message, adapter.run])
      RUBY
      expect(result[0]).to include("test")
      expect(result[1].fetch("success")).to be(false)
      expect(result[1].fetch("failures")).not_to be_empty
    end
  end

  it "reuses discovered Minitest locations when listing and running tests" do
    result = isolated_adapter("minitest", minitest_source, <<~RUBY)
      adapter = Ripr::Integration::Minitest.new([file]).load
      tests = adapter.tests
      ids = ["AdapterTest#test_pass", "AdapterTest#test_fail"]
      lookups = 0
      trace = TracePoint.new(:c_call) do |event|
        lookups += 1 if event.method_id == :instance_method && event.self.equal?(AdapterTest)
      end
      run = trace.enable do
        adapter.tests.first.fetch("file").replace("changed.rb")
        adapter.run(ids, fail_fast: true)
      end
      puts JSON.generate([tests, run, lookups])
    RUBY
    tests, run, lookups = result
    expect(run.fetch("tests").keys).to eq(%w[AdapterTest#test_pass AdapterTest#test_fail])
    expect(run.fetch("failures").map { |failure| failure.fetch("id") }).to eq(["AdapterTest#test_fail"])
    tests.each do |test|
      expect(run.fetch("tests").fetch(test.fetch("id"))).to include(test.except("id"))
    end
    expect(lookups).to eq(0)
  end

  it "skips the remaining tests on request and still cleans up" do
    minitest = isolated_adapter("minitest", <<~RUBY, <<~BODY)
      require "minitest/autorun"
      class StopTest < Minitest::Test
        def teardown = ($cleaned = true)
        def test_a = assert(true)
        def test_b = flunk
      end
    RUBY
      result = Ripr::Integration::Minitest.new([file]).load.run(stop: -> { true })
      puts JSON.generate([result, $cleaned])
    BODY
    rspec = isolated_adapter("rspec", <<~RUBY, <<~BODY)
      RSpec.describe "stop" do
        after(:context) { $cleaned = true }
        it("passes") { expect(true).to be(true) }
        it("fails") { expect(true).to be(false) }
      end
      RSpec.describe("other") { it("fails") { expect(true).to be(false) } }
    RUBY
      adapter = Ripr::Integration::RSpec.new([file]).load
      result = adapter.run(stop: -> { true })
      puts JSON.generate([result, $cleaned, adapter.run])
    BODY
    [minitest, rspec].each do |result, cleaned|
      expect(result).to include("success" => true, "stopped" => true, "failures" => [])
      expect(result.fetch("tests").size).to eq(1)
      expect(cleaned).to be(true)
    end
    expect(rspec.last).to include("success" => false)
    expect(rspec.last.fetch("tests").size).to eq(3)
  end

  it "runs the class hooks of minitest-hooks around each test and attributes their work to it" do
    source = <<~RUBY
      require "minitest/autorun"
      require "minitest/hooks"
      class HookTest < Minitest::Test
        include Minitest::Hooks
        def around_all = $connection = "open".then { |state| super; state }
        def before_all
          super
          ($prepared ||= []) << Ripr::R.current_test
          @value = 1
        end
        def test_first = assert_equal(1, @value)
        def test_second = assert_equal(2, @value)
      end
      class BrokenHookTest < Minitest::Test
        include Minitest::Hooks
        def after_all = raise("cannot clean up")
        def test_pass = assert(true)
      end
    RUBY
    run, prepared, connection = isolated_adapter("minitest", source, <<~RUBY)
      run = Ripr::Integration::Minitest.new([file]).load.run
      puts JSON.generate([run, $prepared, $connection])
    RUBY
    expect(run.fetch("tests").keys).to eq(%w[BrokenHookTest#test_pass HookTest#test_first HookTest#test_second])
    expect(run.fetch("failures")).to match([
                                             { "id" => "BrokenHookTest#test_pass", "message" => include("cannot clean up") },
                                             { "id" => "HookTest#test_second", "message" => include("Expected: 2") }
                                           ])
    expect(prepared).to eq(%w[HookTest#test_first HookTest#test_second])
    expect(connection).to eq("open")
  end

  {
    "minitest" => "require 'minitest/autorun'\nclass BrokenTest < Minitest::Test\n  def test_fail = raise(BrokenError)\nend\n",
    "rspec" => "RSpec.describe('broken') { it('fails') { raise BrokenError } }\n"
  }.each do |framework, tests|
    it "reports a #{framework} failure whose exception cannot produce its message" do
      source = "class BrokenError < StandardError\n  def message = nil.rules\n  def to_s = nil.rules\nend\n#{tests}"
      run = isolated_adapter(framework, source, <<~RUBY)
        adapter = Ripr::Integration.const_get(#{{ 'minitest' => 'Minitest', 'rspec' => 'RSpec' }.fetch(framework).dump}).new([file]).load
        puts JSON.generate(adapter.run(nil, fail_fast: true))
      RUBY
      expect(run.fetch("success")).to be(false)
      expect(run.fetch("failures")).to match([include("message" => "BrokenError (its message raised NoMethodError)")])
    end
  end

  it "reports a failure that Minitest itself cannot handle" do
    source = <<~RUBY
      require "minitest/autorun"
      class BrokenError < StandardError
        def initialize = @callback = proc {}
        def message = nil.rules
      end
      class BrokenTest < Minitest::Test
        def test_fail = raise(BrokenError)
        def test_pass = assert(true)
      end
    RUBY
    run = isolated_adapter("minitest", source, "puts JSON.generate(Ripr::Integration::Minitest.new([file]).load.run)")
    expect(run.fetch("tests").keys).to eq(%w[BrokenTest#test_fail BrokenTest#test_pass])
    expect(run.fetch("failures")).to match([{ "id" => "BrokenTest#test_fail", "message" => include("NoMethodError") }])
  end

  it "runs RSpec groups in the order of the requested examples and leaves out the others" do
    source = <<~RUBY
      $hooks = []
      %w[first second third].each do |name|
        RSpec.describe(name) do
          before(:context) { $hooks << name }
          it("a") { expect(true).to be(true) }
          context("nested") { it("b") { expect(true).to be(true) } }
          context("other") { it("c") { expect(true).to be(true) } }
        end
      end
    RUBY
    runs = isolated_adapter("rspec", source, <<~RUBY)
      adapter = Ripr::Integration::RSpec.new([file]).load
      names = adapter.run_order.to_h { |id| [id.split("[").last.chomp("]"), id] }
      runs = [%w[3:3:1 3:2:1 1:1], %w[2:2:1]].map do |selected|
        result = adapter.run(names.values_at(*selected))
        [names.invert.values_at(*result.fetch("tests").keys), $hooks.slice!(0..)]
      end
      puts JSON.generate(runs)
    RUBY
    expect(runs).to eq([[%w[3:3:1 3:2:1 1:1], %w[third first]], [%w[2:2:1], %w[second]]])
  end

  it "returns the diagnostic for an RSpec suite hook failure" do
    source = <<~RUBY
      RSpec.configure { |config| config.before(:suite) { raise "suite boot failure" } }
      RSpec.describe("suite") { it("passes") { expect(true).to be(true) } }
    RUBY
    result = isolated_adapter("rspec", source, <<~RUBY)
      adapter = Ripr::Integration::RSpec.new([file]).load
      puts JSON.generate(adapter.run)
    RUBY
    expect(result.fetch("success")).to be(false)
    expect(result.fetch("failures").map { |failure| failure.fetch("message") }.join).to include("suite boot failure")
  end

  it "preserves an RSpec file loading failure even if examples were defined first" do
    source = <<~RUBY
      RSpec.describe("suite") { it("passes") { expect(true).to be(true) } }
      raise "load boot failure"
    RUBY
    result = isolated_adapter("rspec", source, <<~RUBY)
      adapter = Ripr::Integration::RSpec.new([file]).load
      puts JSON.generate(adapter.run)
    RUBY
    expect(result.fetch("success")).to be(false)
    expect(result.fetch("failures").map { |failure| failure.fetch("message") }.join).to include("load boot failure")
  end
end
