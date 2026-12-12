# frozen_string_literal: true

require "ripr/reporters"
require "ripr/config"
require "json_schemer"

RSpec.describe Ripr::Reporters do
  let(:mutant) do
    { "id" => "a123456789", "full_id" => "lib/a.rb::A#b::body::comparison::>", "subject" => "A#b",
      "operator" => "comparison", "original" => "x >= 18", "mutated" => "x > 18", "status" => "not_infected",
      "observed" => [[20, 18]], "covering_tests" => [],
      "location" => { "file" => "lib/a.rb", "line" => 2, "column" => 3, "end_line" => 2, "end_column" => 10 } }
  end

  it "emits Ruby language metadata required by the mutation report schema" do
    report = described_class.mte([mutant], { "lib/a.rb" => "x >= 18" }, { "high" => 80, "low" => 60 })
    expect(report.fetch("files").fetch("lib/a.rb").fetch("language")).to eq("ruby")
  end

  it "shows observed return values as Ruby literals" do
    values = {
      ["Float", %w[ASCII-8BIT 4056800000000000]] => "90.0",
      ["String", false, %w[UTF-8 68c3a96c6c6f]] => "héllo".inspect,
      ["Symbol", %w[US-ASCII 73796d]] => ":sym",
      ["Rational", 1, 3] => "(1/3)",
      ["Array", false, [["Integer", 1], ["String", false, %w[UTF-8 61]]]] => '[1, "a"]',
      ["Hash", false, [["NilClass", nil], [["Symbol", %w[US-ASCII 61]], ["Integer", 1]]]] => { a: 1 }.inspect,
      ["Range", true, [false, ["Integer", 1], ["Integer", 2]]] => "1..2",
      ["Range", true, [true, ["NilClass", nil], ["Float", %w[ASCII-8BIT 4000000000000000]]]] => "...2.0",
      ["Data", ["Data", "Point", 1], true, [["Integer", 1]]] => '["Data",["Data","Point",1],true,[["Integer",1]]]'
    }
    values.each do |token, text|
      proof = { "test_id" => "t", "call" => 1, "original" => ["return", ["NilClass", nil]], "mutant" => ["return", token] }
      report = described_class.mte([mutant.merge("status" => "not_revealed", "propagation" => proof)], { "lib/a.rb" => "" }, {})
      reason = report.fetch("files").fetch("lib/a.rb").fetch("mutants").first.fetch("statusReason")
      expect(reason).to include("A#b returned nil → returned #{text} in t (call 1).")
    end
  end

  it "describes a nil-or-exception exit separately from an unknown exit" do
    [[["ambiguous_exit"], "returned nil or raised an exception"], [["unknown"], "had an unknown exit"]].each do |exit, text|
      proof = { "test_id" => "t", "call" => 1, "original" => ["return", ["Integer", 1]], "mutant" => exit }
      report = described_class.mte([mutant.merge("status" => "not_revealed", "propagation" => proof)], { "lib/a.rb" => "" }, {})
      reason = report.fetch("files").fetch("lib/a.rb").fetch("mutants").first.fetch("statusReason")
      expect(reason).to include("A#b returned 1 → #{text} in t (call 1).")
    end
  end

  it "includes the acceptance reason in ignored mutation reports" do
    accepted = mutant.merge("status" => "accepted", "accepted" => "Only strictly positive inputs are supported")
    report = described_class.mte([accepted], { "lib/a.rb" => "" }, {})
    result = report.fetch("files").fetch("lib/a.rb").fetch("mutants").first
    expect(result.fetch("statusReason")).to eq(accepted.fetch("accepted"))
  end

  it "escapes source code and file paths in HTML and workflow annotations" do
    report = described_class.mte([mutant.merge("mutated" => "<script>alert(1)</script>")], { "lib/a.rb" => "" }, {})
    html = described_class.html(report)
    expect(html).not_to include("<script>alert")
    expect(html).to include("&lt;script&gt;")
    expect(described_class.annotation("a,b:c%\r\n", property: true)).to eq("a%2Cb%3Ac%25%0D%0A")
  end

  it "embeds report data safely for the official viewer with an offline fallback" do
    report = described_class.mte([mutant], { "lib/a.rb" => "</script><script>alert(1)</script>" }, {})
    html = described_class.html(report)
    expect(html).to include("mutation-test-report-app", 'data-viewer-version="3.9.0"', "ripr-stage", "fallback-report")
    expect(html).not_to match(%r{<script\b[^>]*\bsrc=["']https?://})
    data = html.match(%r{<script type="application/json" id="mutation-report">(.*?)</script>}m)[1]
    expect(JSON.parse(data)).to eq(report)
    expect(data).not_to include("</script>")
  end

  it "offers observed operands and precise rerun commands to agents" do
    report = described_class.agent([mutant], {})
    gap = report.fetch("gaps").first
    expect(gap.fetch("hint")).to include("[[20,18]]")
    expect(gap.fetch("action")).to eq("add_input")
    expect(gap.fetch("rerun")).to eq("ripr --only a123456789")
  end

  it "includes the planning flags when offering a rerun for a static extra operator" do
    entry = mutant.merge("operator" => "string_literal", "status" => "not_detected", "static" => true, "load_reached" => true)
    gap = described_class.agent([entry], {}).fetch("gaps").first
    expect(gap.fetch("rerun")).to eq("ripr --only a123456789 --static --operators string_literal")
    expect(gap.fetch("accept")).to eq('ripr accept a123456789 --static --operators string_literal --reason "..."')
    expect(gap.fetch("hint")).to include("fresh process")
  end

  it "preserves boot options in agent commands" do
    config = Ripr::Config.load({ rails: true, boot: "config/test environment.rb" })
    gap = described_class.agent([mutant], {}, config: config).fetch("gaps").first
    expect(gap.fetch("rerun")).to eq('ripr --only a123456789 --rails --boot config/test\ environment.rb')
    expect(gap.fetch("accept")).to include('--rails --boot config/test\ environment.rb')
  end

  it "validates the agent protocol and rejects contradictory actions" do
    schema = JSONSchemer.schema(JSON.parse(File.read(File.expand_path("../schema/agent-v1.json", __dir__))))
    report = described_class.agent([mutant], { "since" => nil, "scope" => "node", "framework" => "minitest" })
    expect(schema.validate(report).to_a).to be_empty
    report.fetch("gaps").first["action"] = "add_test"
    expect(schema.valid?(report)).to be(false)
  end
end
