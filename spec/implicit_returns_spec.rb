# frozen_string_literal: true

require "ripr/engine/implicit_returns"

RSpec.describe Ripr::Engine::ImplicitReturns do
  after { Ripr::R.reset }

  def record(site, test, value)
    Ripr::R.current_test = test
    Ripr::R.ret(site, value)
  ensure
    Ripr::R.current_test = nil
  end

  it "keeps return evidence only for selected site and test pairs" do
    result, evidence = described_class.observe(["selected"], %w[first second]) do
      record("other", "first", "unselected site")
      record("selected", "other", "unselected test")
      record("selected", "first", nil)
      record("selected", "second", 2)
      record("selected", "first", "first non-nil return")
    end

    expect(result).to eq("first non-nil return")
    expect(evidence).to eq("selected" => { "first" => [1, "String"], "second" => [0, "Integer"] })
  end

  it "stops admitting new pairs at the observation limit and retains evidence for admitted pairs" do
    tests = Array.new(4096) { |index| "example-#{index}" }
    first_site_tests = tests.take(4095)
    last_test = tests.last
    _, evidence = described_class.observe(%w[first second], tests) do
      first_site_tests.each { |test| record("first", test, nil) }
      record("second", last_test, nil)
      record("first", last_test, true)
      record("second", tests.first, true)
      record("second", last_test, true)
    end

    expect(evidence.keys).to eq(%w[first second])
    expect(evidence.fetch("first").size).to eq(4095)
    expect(evidence.fetch("first").key?(last_test)).to be(false)
    expect(evidence.fetch("second")).to eq(last_test => [1, "TrueClass"])
  end

  it "keeps the last permitted return and ignores the first one beyond the limit" do
    _, evidence = described_class.observe(["selected"], %w[within beyond]) do
      4095.times { record("selected", "within", nil) }
      4096.times { record("selected", "beyond", nil) }
      record("selected", "within", 1)
      record("selected", "beyond", 1)
    end

    expect(evidence.fetch("selected")).to eq("within" => [4095, "Integer"], "beyond" => [4096, nil])
  end

  it "does not let late observations change finished evidence" do
    observer = described_class.new(["selected"], %w[first second])
    Ripr::R.with_return_observer(observer) do
      record("selected", "first", nil)
      finished = observer.finish
      record("selected", "first", 1)
      record("selected", "second", 2)

      expect(finished).to eq("selected" => { "first" => [1, nil] })
    end
  end

  it "keeps a bounded type name and declines anonymous or oversized types" do
    name = "Return#{'A' * 250}"
    longer = "#{name}B"
    named = Class.new
    oversized = Class.new
    stub_const(name, named)
    stub_const(longer, oversized)

    _, evidence = described_class.observe(["selected"], %w[named anonymous oversized]) do
      record("selected", "named", named.new)
      record("selected", "anonymous", Class.new.new)
      record("selected", "oversized", oversized.new)
    end

    stable = described_class.stable(evidence, evidence)
    expect(stable).to eq("selected" => { "named" => [0, name] })
    expect(stable.fetch("selected").fetch("named").last.encoding).to eq(Encoding::UTF_8)
  end

  it "requires both versions to reach the same return in the same test" do
    tests = %w[original_only mutant_only too_short]
    original = { "original_only" => [0, "Integer"], "too_short" => [1, "Integer"] }
    mutant = { "mutant_only" => [1, nil], "too_short" => [1, nil] }

    expect(described_class.compare(original, mutant, tests)).to be_nil
    expect(described_class.compare(nil, mutant, tests)).to be_nil
    expect(described_class.compare(original, nil, tests)).to be_nil
  end
end
