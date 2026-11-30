# frozen_string_literal: true

require_relative "../script/benchmark_corpus"

RSpec.describe BenchmarkCorpus do
  let(:report) do
    {
      "schema" => "ripr.agent/v2",
      "run" => { "metrics" => { "baseline_tests_run" => 12 } },
      "summary" => { "timeout" => 0, "error" => 0, "survived" => 7 },
      "gaps" => [
        { "stage" => "not_propagated", "suggested_inputs" => [[3, 60]] },
        { "stage" => "not_revealed", "propagation" => { "original" => [1], "mutant" => [0] } },
        { "stage" => "not_reached", "comparison_inputs" => { "values" => [0, 2] } },
        { "stage" => "not_reached", "branch_condition" => { "expression" => "ea[0]", "patterns" => ['"<"'] } },
        { "stage" => "not_propagated", "propagation" => { "original" => [1], "mutant" => [1] } },
        { "stage" => "not_detected", "suggested_inputs" => [[0, 1]] },
        { "stage" => "not_reached", "hint" => "Add a test" }
      ]
    }
  end

  it "counts concrete guidance at known stages over all surviving gaps" do
    expect(described_class.diagnostic_result("demo", report)).to include(
      "baseline_tests" => 12, "guided" => 4, "survivors" => 7, "gaps" => report.fetch("gaps")
    )
  end

  it "rejects a report whose gaps omit a survivor" do
    report.fetch("gaps").pop
    expect { described_class.diagnostic_result("demo", report) }.to raise_error(RuntimeError, /demo.*survivors/)
  end

  it "rejects a report with an execution timeout" do
    report.fetch("summary")["timeout"] = 1
    expect { described_class.diagnostic_result("demo", report) }.to raise_error(RuntimeError, /demo.*timeout/)
  end
end
