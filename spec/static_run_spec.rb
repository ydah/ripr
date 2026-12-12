# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "ripr/config"
require "ripr/engine/runner"

RSpec.describe "static mutation worker" do
  def write_static_project(directory)
    FileUtils.mkdir_p(%w[lib test].map { |path| File.join(directory, path) })
    File.write(File.join(directory, "lib/sample.rb"), "module Sample; READY = true; end\n")
    File.write(File.join(directory, "test/sample_test.rb"), <<~RUBY)
      require "minitest/autorun"
      require_relative "../lib/sample"

      class SampleTest < Minitest::Test
        def test_ready = assert_equal(true, Sample::READY)
      end
    RUBY
  end

  def with_static_worker(directory)
    Dir.chdir(directory) do
      paths = %w[lib/sample.rb]
      config = Ripr::Config.load({ static: true, operators: ["boolean_literal"] })
      runner = Ripr::Engine::Runner.new(config, paths)
      mutant = runner.plan.find(&:static)
      plan = runner.send(:static_plan)
      worker = Ripr::Engine::StaticRun.new(config, paths, boot_ms: 0) { plan }
      yield worker, mutant.full_id, plan
    ensure
      worker&.close
    end
  end

  it "replans a static mutation in a different checkout with identical sources" do
    Dir.mktmpdir("ripr-static-checkouts") do |directory|
      original, current = %w[original current].map { |name| File.join(directory, name) }
      [original, current].each { |path| write_static_project(path) }
      with_static_worker(original) do |worker, id|
        worker.prepare
        result = Dir.chdir(current) { worker.call(id, ["SampleTest#test_ready"]) }
        expect(result).to include("success" => false, "failures" => [include("id" => "SampleTest#test_ready")])
      end
    end
  end

  it "rejects a static mutation ID absent from the saved plan and current source" do
    Dir.mktmpdir("ripr-static-removed") do |directory|
      write_static_project(directory)
      with_static_worker(directory) do |worker|
        worker.prepare
        result = worker.call("removed-mutation", ["SampleTest#test_ready"])
        expect(result).to include("status" => "error", "error" => include("static mutation changed before execution: removed-mutation"))
      end
    end
  end

  it "replans when a saved static plan is missing instrumentation" do
    Dir.mktmpdir("ripr-static-incomplete-plan") do |directory|
      write_static_project(directory)
      with_static_worker(directory) do |worker, id, plan|
        plan.delete(:codes)
        worker.prepare
        result = worker.call(id, ["SampleTest#test_ready"])
        expect(result).to include("success" => false, "failures" => [include("id" => "SampleTest#test_ready")])
      end
    end
  end

  it "returns boot failures with a bounded diagnostic from the worker" do
    Dir.mktmpdir("ripr-static-boot") do |directory|
      Dir.chdir(directory) do
        FileUtils.mkdir_p("lib")
        File.write("lib/sample.rb", "module Sample; READY = true; end\n")
        File.write("boot.rb", <<~RUBY)
          require_relative "lib/sample"
          unless Sample::READY
            abort "cannot boot fixture\nload failure\nmissing dependency\nboot stopped\nadditional diagnostic"
          end
        RUBY
        paths = ["lib/sample.rb"]
        config = Ripr::Config.load({ boot: "boot.rb", static: true, operators: ["boolean_literal"] })
        mutant = Ripr::Engine::Runner.new(config, paths).plan.find(&:static)
        worker = Ripr::Engine::StaticRun.new(config, paths, boot_ms: 0)

        expect(worker.call(mutant.full_id, [])).to eq(
          "status" => "error",
          "error" => "static worker failed to boot: cannot boot fixture\nload failure\nmissing dependency\nboot stopped"
        )
      end
    end
  end
end
