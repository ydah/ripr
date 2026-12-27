# frozen_string_literal: true

require "ripr/engine/test_declarations"

RSpec.describe Ripr::Engine::TestDeclarations do
  def setup_source(source) = described_class.setup_source(source)

  let(:minitest) do
    <<~RUBY
      # frozen_string_literal: true
      require "test_helper"

      class Card::SampleTest < ActiveSupport::TestCase
        LIMIT = 18

        setup do
          @age = LIMIT
        end

        test "adult" do
          assert adult?(@age)
        end

        private

        def adult?(age) = age >= LIMIT
      end
    RUBY
  end

  let(:rspec) do
    <<~RUBY
      require "spec_helper"

      RSpec.describe Sample do
        let(:age) { 18 }

        context "with an adult" do
          it "accepts" do
            expect(age).to eq(18)
          end
        end
      end
    RUBY
  end

  it "stays the same when tests or comments change" do
    changes = [
      ["    assert adult?(@age)\n", "    assert true\n    refute false\n"],
      ["  test \"adult\" do", "  test \"renamed\" do"],
      ["  private\n", "  test \"new\" do\n    assert true\n  end\n\n  def test_other = assert(true)\n\n  private\n"],
      ["  setup do", "  # The age of an adult.\n  setup do # note"]
    ]
    changes.each do |before, after|
      expect(setup_source(minitest.sub(before) { after })).to eq(setup_source(minitest)), after
    end
    expect(setup_source(minitest.sub(/  test .*?^  end\n\n/m, ""))).to eq(setup_source(minitest))

    added = rspec.sub("    it", "    specify { expect(age).to be(18) }\n\n    it")
    expect(setup_source(added)).to eq(setup_source(rspec))
    expect(setup_source(rspec.sub("eq(18)", "eq(19)"))).to eq(setup_source(rspec))
  end

  it "changes with every other part of the file" do
    [["LIMIT = 18", "LIMIT = 20"], ["@age = LIMIT", "@age = 20"], ["age >= LIMIT", "age > LIMIT"], ["frozen_string_literal: true", "x"],
     ["test_helper", "other_helper"],
     ["class Card::SampleTest < ActiveSupport::TestCase", "class Card::Other < Base"]].each do |before, after|
      expect(setup_source(minitest.sub(before, after))).not_to eq(setup_source(minitest)), after
    end
    [["{ 18 }", "{ 20 }"], ["with an adult", "with a child"]].each do |before, after|
      expect(setup_source(rspec.sub(before, after))).not_to eq(setup_source(rspec)), after
    end
  end

  describe ".contained_loads" do
    def loads(source, uses: { "SampleTest" => 1, "Helper" => 1 })
      described_class.contained_loads(source, path: "/app/test/sample_test.rb", uses:)
    end

    it "returns what a file loads that declares only its own classes or groups" do
      expect(loads(minitest)).to eq(["test_helper"])
      expect(loads(minitest.sub("  setup do", "  include Cards\n  self.use_transactional_tests = false\n\n  setup do")))
        .to eq(["test_helper", "include Cards"])
      expect(loads("require_relative \"helper\"\n#{minitest}")).to eq(%w[/app/test/helper test_helper])
      expect(loads(rspec)).to eq(["spec_helper"])
      expect(loads(rspec.sub("    it", "    it_behaves_like \"a card\"\n    it"))).to eq(["spec_helper", "it_behaves_like \"a card\""])
    end

    it "rejects a file that can change the tests of other files" do
      expect(loads(minitest, uses: { "SampleTest" => 2 })).to be_nil
      ["AGE = 18", "def age = 18", "$age = 18", "Sample.age = 18", "module Helper; end", "class Card::SampleTest; end",
       "class Helper < Base; end"].each do |statement|
        expect(loads("#{minitest}\n#{statement}\n")).to be_nil, statement
      end
      ["AGE = Sample.age", "Sample.age = 18", "register self", "%w[a b].each { |name| test(name) { } }", "setup(&Sample.setup)",
       "def self.inherited(test) = super", "class Helper; end", "AGE = `date`", "AGE = ($age = 18)",
       "AGE = \"\#{Sample}\""].each do |statement|
        expect(loads(minitest.sub("  LIMIT = 18", "  #{statement}"))).to be_nil, statement
      end
      ["AGE = 18", "Sample.age = 18", "class Helper; end", "it(Sample.name) { }",
       "%w[a b].each { |name| it(name) { } }"].each do |statement|
        expect(loads(rspec.sub("    it", "    #{statement}\n    it"))).to be_nil, statement
      end
      expect(loads(minitest.sub("< ActiveSupport::TestCase", "< build(Sample)"))).to be_nil
      expect(loads("RSpec.shared_examples(\"adult\") { it(\"accepts\") { } }\n")).to be_nil
    end
  end

  it "keeps tests that code in other files can run or that Ruby code declares" do
    [
      "class Helper < Base\n  def test_value = 18\nend\n",
      "class SampleTest < Minitest::Test\n  def self.test_value = 18\nend\n",
      "class SampleTest < Minitest::Test\n  [18].each { |age| define_method(\"test_18\") { age } }\nend\n",
      "class SampleTest < Minitest::Test\n  test(name(18)) { 18 }\nend\n",
      "RSpec.shared_examples \"adult\" do\n  it(\"accepts\") { 18 }\nend\n",
      "RSpec.describe \"adult\" do\n  it(\"accepts\", age: 18) { 18 }\nend\n"
    ].each do |source|
      expect(setup_source(source)).to eq(source)
    end
  end
end
