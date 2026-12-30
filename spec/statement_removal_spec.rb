# frozen_string_literal: true

require "ripr/core/analyzer"

RSpec.describe "Mutations that match the displayed code" do
  def mutated(code, operator)
    Ripr::Core::Analyzer.call(code, "lib/sample.rb", operators: [operator]).fetch(:mutants)
  end

  it "keeps the first assignment of nil, which only declares the variables" do
    removed = ->(body) { mutated("def read(list)\n#{body}\n  list\nend\n", "statement_removal").map { |mutant| mutant.fetch(:original) } }
    expect(removed.call("  seen = last = nil")).to be_empty
    expect(removed.call("  list.each do |item|\n    seen = nil\n    seen = item\n  end").grep(/nil\z/)).to be_empty
    expect(removed.call("  seen = 1\n  seen = nil")).to eq(["seen = 1", "seen = nil"])
    expect(removed.call("  list = nil")).to eq(["list = nil"])
    expect(removed.call("  seen = false")).to eq(["seen = false"])
    expect(removed.call("  seen = 1\n  def last = 1\n  if list.any?\n    seen = nil\n    list.pop\n  end")).to include("seen = nil")
    expect(removed.call("  while list.any?\n    seen = nil\n    seen = list.pop\n  end")).to include("seen = nil")
  end

  it "keeps the opening of a heredoc only if its body follows the removed statement" do
    removed = ->(body) { mutated("def read\n#{body}\n  1\nend\n", "statement_removal").map { |mutant| mutant.fetch(:mutated) } }
    expect(removed.call("  show(<<~TEXT)\n    a\n  TEXT")).to eq(["(<<~TEXT; nil)"])
    expect(removed.call("  show(<<~TEXT,\n    a\n  TEXT\n    2)")).to eq(["nil"])
  end

  it "shows a changed integer in the base of the original and keeps the mutation ID" do
    shown = ->(literal) { mutated("def mode = #{literal}\n", "integer_literal").map { |mutant| mutant.fetch(:mutated) } }
    expect(shown.call("0o755")).to eq(%w[0o756 0o754 0])
    expect(shown.call("0755")).to eq(%w[0756 0754 0])
    expect(shown.call("0xff")).to eq(%w[0x100 0xfe 0])
    expect(shown.call("0b10")).to eq(%w[0b11 0b1 0])
    expect(shown.call("-0x1")).to eq(%w[0 -0x2])
    expect(shown.call("1_000")).to eq(%w[1001 999 0])
    expect(mutated("def mode = 0o755\n", "integer_literal").first.fetch(:full_id)).to end_with("::integer_literal::494")
    byte = "def ascii?(byte)\n  case byte\n  when 0x80 then false\n  end\nend\n"
    expect(mutated(byte, "case_when").map { |mutant| mutant.fetch(:mutated) }).to eq(["->(*) { false }"])
  end
end
