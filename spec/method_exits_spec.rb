# frozen_string_literal: true

require "json"
require "tmpdir"
require "ripr/config"
require "ripr/core/analyzer"
require "ripr/core/instrumenter"
require "ripr/engine/child"
require "ripr/engine/runner"
require "ripr/loader"
require "ripr/engine/method_exits"

RSpec.describe Ripr::Engine::MethodExits do
  let(:subject_class) do
    Class.new do
      def compute(value)
        return [1, compute(value - 1)] if value.is_a?(Integer) && value.positive?

        value
      end

      def fail_with(error)
        raise error
      end

      def delegate(error)
        fail_with(error)
      end

      def suppress(error)
        fail_with(error)
      ensure
        return nil # rubocop:disable Lint/EnsureReturn -- Exercise an intentionally suppressed exception.
      end

      def nonlocal
        throw :exit_test
      end
    end
  end

  after { Ripr::R.reset }

  def as_test(id)
    Ripr::R.current_test = id
    yield
  ensure
    Ripr::R.current_test = nil
  end

  it "tells when later tests cannot change the diagnosis" do
    targets = { "Sample#compute" => subject_class.instance_method(:compute) }
    _, original = described_class.observe(targets) { as_test("first") { subject_class.new.compute(0) } }
    described_class.observe(targets) do |observer|
      as_test("first") do
        subject_class.new.compute(0)
        expect(observer).not_to be_revealed(original)
      end
      as_test("second") do
        subject_class.new.compute(1)
        expect(observer).not_to be_revealed(original)
        expect(observer).to be_revealed({ "Sample#compute" => { "second" => [["return", %w[Other value]]] } })
      end
      expect(observer).not_to be_exhausted
      20.times { |index| as_test("test #{index}") { 20.times { subject_class.new.compute(0) } } }
      expect(observer).to be_exhausted
    end
  end

  def returned(value)
    ["return", Ripr::Value.snapshot(value)]
  end

  def with_target_source(source)
    Dir.mktmpdir("ripr-method-targets") do |directory|
      Dir.chdir(directory) do
        path = "sample.rb"
        File.write(path, source)
        config = Ripr::Config.load({ operators: ["comparison"] })
        yield Ripr::Engine::Runner.new(config, [path]).plan, path
      end
    end
  ensure
    Object.send(:remove_const, :MethodExitsResolveFixture) if defined?(MethodExitsResolveFixture)
    Object.send(:remove_method, :ripr_resolver_top_level) if Object.private_method_defined?(:ripr_resolver_top_level, false)
  end

  it "resolves loaded definitions from a Runner plan, including top-level private methods" do
    with_target_source(<<~RUBY) do |definitions, path|
      module MethodExitsResolveFixture
        class Nested
          def within?(value)
            value >= 0 && value <= 5
          end

          def self.positive?(value)
            value > 0
          end
        end
      end

      def ripr_resolver_top_level(value)
        value == 1
      end
    RUBY
      load path
      targets = described_class.targets(definitions)

      expect(targets).to eq(
        "MethodExitsResolveFixture::Nested#within?" => MethodExitsResolveFixture::Nested.instance_method(:within?),
        "MethodExitsResolveFixture::Nested.positive?" => MethodExitsResolveFixture::Nested.method(:positive?),
        "Object#ripr_resolver_top_level" => Object.instance_method(:ripr_resolver_top_level)
      )
      expect(targets).to be_frozen
      expect(described_class.public_subjects(targets)).to eq(
        "MethodExitsResolveFixture::Nested#within?" => true, "MethodExitsResolveFixture::Nested.positive?" => true
      )
    end
  end

  it "leaves autoload and missing-constant hooks untouched" do
    with_target_source(<<~RUBY) do |definitions, path|
      module MethodExitsResolveFixture
        class Unloaded
          def check(value)
            value > 0
          end
        end

        class Missing
          def check(value)
            value > 0
          end
        end
      end
    RUBY
      namespace = Module.new do
        def self.const_missing(name)
          raise "checked missing constant #{name}"
        end
      end
      Object.const_set(:MethodExitsResolveFixture, namespace)
      namespace.autoload(:Unloaded, File.expand_path(path))

      expect(described_class.targets(definitions)).to be_empty
      expect(namespace.autoload?(:Unloaded, false)).to eq(File.expand_path(path))
    end
  end

  it "resolves native method tables without invoking reflection overrides" do
    with_target_source(<<~RUBY) do |definitions, path|
      module MethodExitsResolveFixture
        class Nested
          def self.check(value)
            value >= 0
          end
        end
      end
    RUBY
      load path
      namespace = MethodExitsResolveFixture
      owner = namespace::Nested
      expected = owner.method(:check)
      %i[const_defined? const_get autoload? name].each do |name|
        namespace.define_singleton_method(name) { |*| raise "called custom #{name}" }
      end
      %i[method singleton_class instance_method name respond_to_missing?].each do |name|
        owner.define_singleton_method(name) { |*| raise "called custom #{name}" }
      end

      expect(described_class.targets(definitions)).to eq("MethodExitsResolveFixture::Nested.check" => expected)
      missing = definitions.first.with(subject: "MethodExitsResolveFixture::Nested.missing")
      expect(described_class.targets([missing])).to be_empty
    end
  end

  it "requires a unique path, definition line, and owner for each target" do
    with_target_source(<<~RUBY) do |definitions, path|
      module MethodExitsResolveFixture
        class Parent
          def check(value)
            value >= 0
          end

          alias_method :copy, :check
        end

        class Child < Parent
        end
      end
    RUBY
      load path
      definition = definitions.first
      Dir.mkdir("different")
      File.write("different/sample.rb", File.read(path))
      wrong_file = definition.with(location: definition.location.with(file: "different/sample.rb"))
      wrong_line = definition.with(method_start: definition.method_start + 1)
      alias_definition = definition.with(subject: "MethodExitsResolveFixture::Parent#copy")
      inherited = definition.with(subject: "MethodExitsResolveFixture::Child#check")
      duplicate = definition.with(subject: "#{definition.subject}[2]")

      [wrong_file, wrong_line, alias_definition, inherited, duplicate, definition.with(static: true)].each do |unresolved|
        expect(described_class.targets([unresolved])).to be_empty
      end
      expect(described_class.targets([definition, duplicate])).to be_empty
      expect(described_class.targets([definition, wrong_file])).to be_empty

      File.symlink(path, "link.rb")
      symlink = definition.with(location: definition.location.with(file: "link.rb"))
      expect(described_class.targets([symlink]).keys).to eq([definition.subject])
    end
  end

  it "returns the result and a frozen empty observation map when no methods are selected" do
    result = { "success" => true }
    actual, observations = described_class.observe({}) { result }

    expect(actual).to be(result)
    expect(observations).to eq({})
    expect(observations).to be_frozen
  end

  it "attributes alias calls to the original Ruby body and omits native evidence" do
    instance = Class.new do
      def compute(value) = value
      alias_method :compute_copy, :compute
    end.new
    targets = { "original" => instance.method(:compute), "alias" => instance.method(:compute_copy),
                "native" => instance.method(:object_id) }

    _, observations = described_class.observe(targets) do
      as_test("example") do
        instance.compute(1)
        instance.compute_copy(2)
        instance.object_id
      end
    end

    expect(observations).to eq("original" => { "example" => [returned(1), returned(2)] }, "alias" => nil, "native" => nil)
  end

  it "records ordered exits from the selected body and keeps test identities separate" do
    instance = subject_class.new
    targets = { "Sample#compute" => subject_class.instance_method(:compute) }
    result, observations = described_class.observe(targets) do
      as_test("first") do
        instance.compute(1)
        instance.compute(false)
      end
      as_test("second") { instance.compute(:other) }
      :adapter_result
    end

    expect(result).to eq(:adapter_result)
    expect(observations).to eq("Sample#compute" => {
                                 "first" => [returned([1, 0]), returned(0), returned(false)], "second" => [returned(:other)]
                               })
    expect { JSON.generate(observations) }.not_to raise_error
  end

  it "records a verified exception unwind through nested calls" do
    instance = subject_class.new
    targets = { "Sample#delegate" => instance.method(:delegate), "Sample#fail_with" => instance.method(:fail_with) }
    observations = nil
    expect do
      _, observations = described_class.observe(targets) do
        as_test("assertion") do
          instance.delegate(ArgumentError.new("invalid"))
        rescue ArgumentError
          :handled
        end
      end
    end.not_to raise_error

    expected = { "assertion" => [%w[raise ArgumentError]] }
    expect(observations).to eq("Sample#delegate" => expected, "Sample#fail_with" => expected)
  end

  it "leaves an unwind from a user-defined exception ambiguous" do
    instance = subject_class.new
    exception_type = Class.new(StandardError)
    stub_const("UnexpectedSampleFailure", exception_type)
    targets = { "Sample#fail_with" => instance.method(:fail_with) }

    _, observations = described_class.observe(targets) do
      as_test("example") do
        instance.fail_with(exception_type.new)
      rescue UnexpectedSampleFailure
        :handled
      end
    end

    expect(observations).to eq("Sample#fail_with" => { "example" => [["ambiguous_exit"]] })
    expect(described_class.stable(observations, observations)).to be_empty
  end

  it "discards observed exits when their method is removed during the run" do
    instance = subject_class.new
    _, observations = described_class.observe("Sample#compute" => instance.method(:compute)) do
      as_test("first") { instance.compute(false) }
      subject_class.remove_method(:compute)
    end

    expect(observations).to eq("Sample#compute" => nil)
  end

  it "keeps nil exits without proof of normal return or exception unwind ambiguous" do
    instance = subject_class.new
    targets = { "nil" => instance.method(:compute), "ensure" => instance.method(:suppress), "throw" => instance.method(:nonlocal) }
    _, observations = described_class.observe(targets) do
      as_test("example") do
        instance.compute(nil)
        instance.suppress(TypeError.new("suppressed"))
        catch(:exit_test) { instance.nonlocal }
      end
    end

    expect(observations).to eq(%w[nil ensure throw].to_h { |name| [name, { "example" => [["ambiguous_exit"]] }] })
    expect(described_class.stable(observations, observations)).to be_empty
  end

  it "does not let an unrelated rescue confirm a suppressed exception" do
    instance = subject_class.new
    error = ArgumentError.new("reused")
    _, observations = described_class.observe("Sample#suppress" => instance.method(:suppress)) do
      as_test("example") do
        instance.suppress(error)
        begin
          raise error
        rescue ArgumentError
          :handled
        end
      end
    end

    expect(observations).to eq("Sample#suppress" => { "example" => [["ambiguous_exit"]] })
  end

  it "does not attribute an already unwinding exception to a method called from ensure" do
    instance = subject_class.new
    error = ArgumentError.new("same object")
    _, observations = described_class.observe("Sample#suppress" => instance.method(:suppress)) do
      as_test("example") do
        begin
          raise error
        ensure
          instance.suppress(error)
        end
      rescue ArgumentError
        :handled
      end
    end

    expect(observations).to eq("Sample#suppress" => { "example" => [["ambiguous_exit"]] })
  end

  it "falls back for opaque values, unowned calls, and Data identities that might differ across processes" do
    instance = subject_class.new
    method = instance.method(:compute)
    _, observations = described_class.observe("Sample#compute" => method) do
      as_test("opaque") { instance.compute(Object.new) }
      as_test("data") { instance.compute([Data.define(:x).new(1)]) }
    end

    expect(observations).to eq("Sample#compute" => { "opaque" => [["unknown"]], "data" => [["unknown"]] })
    expect(described_class.stable(observations, observations)).to be_empty
    _, unowned = described_class.observe("Sample#compute" => method) { instance.compute(true) }
    expect(unowned).to eq("Sample#compute" => nil)
  end

  it "keeps method exit evidence within the serialized byte limit" do
    instance = subject_class.new
    strings = ["a" * 1_024, "b" * 1_024, "c" * 1_024, "d" * 942].map { |string| string.encode(Encoding::US_ASCII) }
    fits = [*strings, 10]
    exceeds = [*strings, 100]
    expect(JSON.generate(Ripr::Value.snapshot(fits)).bytesize).to eq(8_192)
    expect(JSON.generate(Ripr::Value.snapshot(exceeds)).bytesize).to eq(8_193)

    _, observations = described_class.observe("Sample#compute" => instance.method(:compute)) do
      as_test("example") { [fits, exceeds].each { |value| instance.compute(value) } }
    end

    expect(observations).to eq("Sample#compute" => { "example" => [returned(fits), ["unknown"]] })
  end

  it "compares repeatable original observations with calls in the mutant's test subset" do
    original = { "A" => { "first" => [returned([1])], "other" => [returned(false)] }, "B" => { "first" => [returned(true)] } }
    repeated = { "A" => original.fetch("A"), "B" => { "first" => [returned(false)] } }
    stable = described_class.stable(original, repeated)
    expect(stable).to eq("A" => original.fetch("A"))

    expect(described_class.compare(stable.fetch("A"), { "first" => [returned([1])] }, ["first"])).to eq("status" => "not_propagated")
    changed = described_class.compare(stable.fetch("A"), { "first" => [returned([2])] }, ["first"])
    expect(changed).to eq("status" => "not_revealed", "propagation" => {
                            "test_id" => "first", "call" => 1, "original" => returned([1]), "mutant" => returned([2])
                          })
    expect(described_class.compare(stable.fetch("A"), { "first" => [nil] }, ["first"])).to be_nil
    expect(described_class.compare(stable.fetch("A"), {}, ["first"])).to be_nil
  end

  it "requires observations from both runs and at least one comparable test" do
    observed = { "example" => [returned(1)] }

    expect(described_class.compare(nil, observed, ["example"])).to be_nil
    expect(described_class.compare(observed, nil, ["example"])).to be_nil
    expect(described_class.compare(observed, observed, [])).to be_nil
  end

  it "proves a change when a normal non-nil result becomes an ambiguous exit" do
    original = { "test" => [returned(true)] }
    result = described_class.compare(original, { "test" => [["ambiguous_exit"]] }, ["test"])

    expect(result.fetch("status")).to eq("not_revealed")
    expect(result.fetch("propagation").fetch("mutant")).to eq(["ambiguous_exit"])
    expect(described_class.compare({ "test" => [%w[raise ArgumentError]] }, { "test" => [["ambiguous_exit"]] }, ["test"])).to be_nil
  end

  it "retains independently repeatable tests without proving unchanged exits for incomplete evidence" do
    original = {
      "Sample" => { "stable" => [returned(true)], "opaque" => [nil],
                    "ambiguous" => [described_class::AMBIGUOUS_EXIT], "unstable" => [returned(1)] }
    }
    repeated = { "Sample" => original.fetch("Sample").merge("unstable" => [returned(2)]) }
    stable = described_class.stable(original, repeated)

    expect(stable).to eq("Sample" => { "stable" => [returned(true)] })
    expect(stable).to be_frozen
    expect(stable.fetch("Sample")).to be_frozen
    subset = original.fetch("Sample").keys
    expect(described_class.compare(stable.fetch("Sample"), repeated.fetch("Sample"), subset)).to be_nil

    mutant = repeated.fetch("Sample").merge("stable" => [returned(false)])
    expect(described_class.compare(stable.fetch("Sample"), mutant, subset)).to eq(
      "status" => "not_revealed",
      "propagation" => { "test_id" => "stable", "call" => 1, "original" => returned(true), "mutant" => returned(false) }
    )
    expect(described_class.stable(original, {})).to be_empty
  end

  it "reports a change in the number of calls when both runs observed the test" do
    original = { "test" => [returned(1)] }
    mutant = { "test" => [returned(1), returned(1)] }

    result = described_class.compare(original, mutant, ["test"])
    expect(result.fetch("status")).to eq("not_revealed")
    expect(result.fetch("propagation")).to include("call" => 2, "original" => ["not_called"], "mutant" => returned(1))

    result = described_class.compare(mutant, original, ["test"])
    expect(result.fetch("status")).to eq("not_revealed")
    expect(result.fetch("propagation")).to include("call" => 2, "original" => returned(1), "mutant" => ["not_called"])
  end

  it "reports an extra call whose return value could not be compared" do
    instance = subject_class.new
    targets = { "Sample#compute" => instance.method(:compute) }
    _, before = described_class.observe(targets) { as_test("example") { instance.compute(false) } }
    _, after = described_class.observe(targets) do
      as_test("example") do
        instance.compute(false)
        instance.compute(Object.new)
      end
    end

    result = described_class.compare(before.fetch("Sample#compute"), after.fetch("Sample#compute"), ["example"])
    expect(result).to eq("status" => "not_revealed", "propagation" => {
                           "test_id" => "example", "call" => 2, "original" => ["not_called"], "mutant" => ["unknown"]
                         })
  end

  it "compares completed calls on either side of a short, truncated trace" do
    instance = subject_class.new
    targets = { "Sample#compute" => instance.method(:compute) }
    capture = lambda do |prior_calls, value|
      _, observations = described_class.observe(targets) do
        prior_calls.times { |index| as_test("earlier #{index / 32}") { instance.compute(false) } }
        as_test("example") do
          instance.compute(value)
          instance.compute(true)
        end
      end
      observations.fetch("Sample#compute")
    end
    truncated = capture.call(255, false)
    complete = capture.call(0, false)
    changed = capture.call(0, true)
    expect(truncated.fetch("example")).to eq([returned(false), ["truncated"]])

    expect(described_class.compare(truncated, complete, ["example"])).to be_nil
    expect(described_class.compare(complete, truncated, ["example"])).to be_nil
    expect(described_class.compare(truncated, changed, ["example"]).fetch("propagation")).to include(
      "call" => 1, "original" => returned(false), "mutant" => returned(true)
    )
    expect(described_class.compare(changed, truncated, ["example"]).fetch("propagation")).to include(
      "call" => 1, "original" => returned(true), "mutant" => returned(false)
    )
  end

  it "uses a repeatable known exit even when other calls are unknown" do
    ambiguous = described_class::AMBIGUOUS_EXIT
    unknown = described_class::UNKNOWN_EXIT
    original = { "test" => [unknown, returned(true), ambiguous], "unfinished" => [nil, returned(true)] }
    stable = described_class.stable({ "Sample" => original }, { "Sample" => original })

    expect(stable).to eq("Sample" => { "test" => original.fetch("test") })
    unchanged = { "test" => [returned(false), returned(true), returned(3)] }
    expect(described_class.compare(stable.fetch("Sample"), unchanged, ["test"])).to be_nil
    expect(described_class.compare({ "test" => [returned(true)] }, { "test" => [unknown] }, ["test"])).to be_nil
    changed = { "test" => [returned(false), returned(false), returned(3)] }
    expect(described_class.compare(stable.fetch("Sample"), changed, ["test"])).to eq(
      "status" => "not_revealed",
      "propagation" => { "test_id" => "test", "call" => 2, "original" => returned(true), "mutant" => returned(false) }
    )
  end

  it "keeps observations immutable" do
    instance = subject_class.new
    targets = { "Sample#compute" => instance.method(:compute) }
    _, observations = described_class.observe(targets) { as_test("small") { instance.compute([+"entry"]) } }
    expect(observations).to be_frozen
    expect(observations.fetch("Sample#compute")).to be_frozen
    expect(observations.fetch("Sample#compute").fetch("small")).to be_frozen
  end

  it "preserves observed exits through the per-test call limit" do
    instance = subject_class.new
    targets = { "Sample#compute" => instance.method(:compute) }
    _, observations = described_class.observe(targets) do
      as_test("test") { 32.times { instance.compute(false) } }
    end
    expect(observations).to eq("Sample#compute" => { "test" => Array.new(32, returned(false)) })

    limit = described_class::MAX_CALLS_PER_TEST
    capture = lambda do |first, count|
      described_class.observe(targets) do
        as_test("large") do
          instance.compute(first)
          (count - 1).times { instance.compute(false) }
        end
        as_test("later") { instance.compute(false) }
      end.last
    end

    original = capture.call(false, limit + 1)
    repeat = capture.call(false, limit + 1)
    stable = described_class.stable(original, repeat).fetch("Sample#compute")
    changed = JSON.parse(JSON.generate(capture.call(true, limit + 1))).fetch("Sample#compute")
    shorter = capture.call(false, limit - 1).fetch("Sample#compute")

    expect(stable.fetch("later")).to eq([returned(false)])
    expect(described_class.compare(stable, changed, ["large"])).to eq(
      "status" => "not_revealed",
      "propagation" => { "test_id" => "large", "call" => 1, "original" => returned(false), "mutant" => returned(true) }
    )
    expect(described_class.compare(stable, original.fetch("Sample#compute"), ["large"])).to be_nil
    expect(described_class.compare(stable, shorter, ["large"])).to be_nil
    expect(described_class.compare(shorter, stable, ["large"])).to be_nil
  end

  it "preserves the enclosing method's exit when a callee reaches the per-test limit" do
    instance = Class.new do
      def outer
        33.times { inner }
        :complete
      end

      def inner = 7
    end.new
    targets = { "outer" => instance.method(:outer), "inner" => instance.method(:inner) }

    _, observations = described_class.observe(targets) { as_test("example") { instance.outer } }

    expect(observations.fetch("outer")).to eq("example" => [returned(:complete)])
    expect(observations.fetch("inner")).to eq("example" => Array.new(32, returned(7)) + [["truncated"]])
  end

  it "keeps complete tests when calls across tests exceed the per-subject limit" do
    instance = subject_class.new
    targets = { "Sample#compute" => instance.method(:compute) }
    _, overflow = described_class.observe(targets) do
      8.times { |test| as_test("test #{test}") { 32.times { instance.compute(false) } } }
      as_test("one more test") { instance.compute(false) }
    end
    retained = (0...8).to_h { |test| ["test #{test}", Array.new(32, returned(false))] }
    expect(overflow).to eq("Sample#compute" => retained)
  end

  it "preserves exits from subjects within the total call limit when a later subject exceeds it" do
    instances = Array.new(17) do
      klass = Class.new do
        def compute(value)
          value
        end
      end
      klass.new
    end
    targets = instances.each_with_index.to_h { |instance, index| ["Subject#{index}", instance.method(:compute)] }

    _, observations = described_class.observe(targets) do
      instances.first(16).each do |instance|
        8.times { |test| as_test("test #{test}") { 32.times { instance.compute(false) } } }
      end
      as_test("one more test") { instances.last.compute(false) }
    end

    exits_by_test = (0...8).to_h { |test| ["test #{test}", Array.new(32, returned(false))] }
    expect(observations).to eq((0...16).to_h { |index| ["Subject#{index}", exits_by_test] }.merge("Subject16" => nil))
  end

  it "traces a method compiled by the instrumenting loader in the baseline and its fork" do
    source = <<~RUBY
      module MethodExitsFixture
        def self.adult(age)
          age >= 18
        end
      end
    RUBY
    Dir.mktmpdir("ripr-method-exits") do |directory|
      path = File.join(directory, "method_exits_fixture.rb")
      File.write(path, source)
      plan = Ripr::Core::Analyzer.call(source, path, operators: ["comparison"])
      instrumented = Ripr::Core::Instrumenter.call(source, path, plan.fetch(:sites))
      loader = Ripr::Loader.new({ path => instrumented.fetch(:code) })
      loader.install
      load path
      table = instrumented.fetch(:site_table)
      Ripr::R.configure(table)
      definitions = plan.fetch(:mutants).map { |mutant| Ripr::Engine::Mutant.from_analysis(mutant, invalid: false) }
      targets = described_class.targets(definitions)
      _, original = described_class.observe(targets) { as_test("test") { MethodExitsFixture.adult(18) } }
      child = Ripr::Engine::Child.call(timeout_ms: 2_000) do
        Ripr::R.activate(table.keys.first, 1)
        described_class.observe(targets) { as_test("test") { MethodExitsFixture.adult(18) } }.last
      end

      result = described_class.compare(original.values.first, child.values.first, ["test"])
      expect(result.fetch("status")).to eq("not_revealed")
      expect(result.fetch("propagation").values_at("original", "mutant")).to eq([returned(true), returned(false)])
    ensure
      loader&.uninstall
      Object.send(:remove_const, :MethodExitsFixture) if defined?(MethodExitsFixture)
    end
  end

  it "retains complete tests after the per-subject budget and skips incomplete comparisons" do
    instance = Class.new do
      def value = 1
    end.new
    exits = Ripr::Engine::MethodExits
    _, observations = exits.observe("value" => instance.method(:value)) do
      8.times { |index| as_test(index.to_s) { 32.times { instance.value } } }
      as_test("overflow") { 33.times { instance.value } }
    end

    expected = ["return", ["Integer", 1]]
    expect(observations.fetch("value")).to eq((0..7).to_h { |index| [index.to_s, Array.new(32, expected)] })
    stable = exits.stable(observations, observations).fetch("value")
    expect(exits.compare(stable, observations.fetch("value"), %w[0 overflow])).to be_nil
  end

  it "removes recursive frames after overflow and keeps later tests observable" do
    instance = Class.new do
      def recursive(depth)
        recursive(depth - 1) if depth.positive?
        1
      end

      def other = 2
    end.new
    _, observations = Ripr::Engine::MethodExits.observe("recursive" => instance.method(:recursive), "other" => instance.method(:other)) do
      as_test("overflow") do
        Fiber.new { instance.recursive(33) }.resume
        instance.recursive(1)
      end
      as_test("small") { Fiber.new { instance.recursive(1) }.resume }
      as_test("other") { instance.other }
    end

    expect(observations).to eq(
      "recursive" => { "small" => Array.new(2, ["return", ["Integer", 1]]) },
      "other" => { "other" => [["return", ["Integer", 2]]] }
    )
  end

  it "drops suspended tests when the subject stops observing calls" do
    instance = Class.new do
      def value(pause: false)
        Fiber.yield if pause
        1
      end
    end.new
    pending = Fiber.new { instance.value(pause: true) }
    exits = Ripr::Engine::MethodExits
    _, observations = exits.observe("value" => instance.method(:value)) do
      as_test("pending") { pending.resume }
      as_test("complete") { instance.value }
      as_test("overflow") { 33.times { instance.value } }
    end

    stable = exits.stable(observations, observations).fetch("value")
    expect(stable.keys).to contain_exactly("complete", "overflow")
    expect(exits.compare(stable, observations.fetch("value"), ["overflow"])).to be_nil
  end

  it "rejects a tracked call that resumes under a capped test" do
    instance = Class.new do
      def value(number)
        yield if block_given?
        number
      end

      def helper
        yield if block_given?
      end
    end.new
    targets = { "value" => instance.method(:value), "helper" => instance.method(:helper) }
    limit = described_class::MAX_CALLS_PER_TEST

    [limit, limit + 1].each do |count|
      pending = Fiber.new do
        instance.value(1) do
          instance.helper do
            Fiber.yield
            instance.value(2) { Fiber.yield }
            Fiber.yield
          end
        end
      end

      _, observations = described_class.observe(targets) do
        as_test("overflow") { count.times { instance.value(0) } }
        as_test("pending") { pending.resume }
        as_test("overflow") { pending.resume }
        instance.helper
        as_test("pending") { pending.resume }
      end

      expect(observations).to eq("value" => nil, "helper" => nil)
    end
  end
end
