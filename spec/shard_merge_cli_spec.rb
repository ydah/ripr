# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "shellwords"
require "tmpdir"
require "ripr/snapshot"

RSpec.describe "ripr merge" do
  let(:root) { File.expand_path("..", __dir__) }

  def in_project(test_source: nil, files: {})
    Dir.mktmpdir("ripr-shard-aggregate") do |directory|
      fixture = File.join(root, "test/fixtures/projects/minitest_basic")
      %w[lib test].each { |path| FileUtils.cp_r(File.join(fixture, path), directory) }
      File.write(File.join(directory, "test/sample_test.rb"), test_source) if test_source
      File.write(File.join(directory, ".gitignore"), ".ripr/\ntest/fixtures/\n")
      files.each do |name, contents|
        path = File.join(directory, name)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, contents)
      end
      %w[init add commit].zip([["-q"], ["."], ["-qm", "fixture"]]).each do |command, arguments|
        _, error, status = Open3.capture3("git", "-c", "user.name=Ripr", "-c", "user.email=ripr@example.test",
                                          "-c", "maintenance.auto=false", command, *arguments, chdir: directory)
        expect(status).to be_success, error
      end
      yield directory
    end
  end

  def ripr(directory, *arguments, expected: 0, environment: {}, executable: File.join(root, "exe/ripr"))
    output, error, status = Open3.capture3(environment, RbConfig.ruby, executable,
                                           *arguments, "--jobs", "1", "--no-samples", chdir: directory)
    expect(status.exitstatus).to eq(expected), error
    yield error if block_given?
    output
  end

  it "rejects a different merge environment and ignores a merged cache when runtime inputs or dependencies change" do
    test = <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/sample"
      require_relative "../.ripr/feature"
      class SampleTest < Minitest::Test
        def test_adult
          assert Sample.adult?(18) if ENV["RIPR_FRAGMENT_TEST"] == "enabled" && SHARD_MERGE_FEATURE
        end
      end
    RUBY
    in_project(test_source: test) do |directory|
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      dependency = File.join(directory, ".ripr/feature.rb")
      File.write(dependency, "SHARD_MERGE_FEATURE = true\n")
      enabled = { "RIPR_FRAGMENT_TEST" => "enabled" }
      disabled = { "RIPR_FRAGMENT_TEST" => "disabled" }
      options = %w[--operators comparison --reporter agent]
      ripr(directory, "shard-plan", "1", *options, environment: enabled)
      ripr(directory, "--shard", "1/1", *options, environment: enabled)
      snapshot = File.join(directory, ".ripr/snapshot.json")
      File.write(snapshot, "snapshot sentinel")

      fragment = ".ripr/report/shard.json"
      ripr(directory, "merge", fragment, *options, environment: disabled, expected: 1) do |error|
        expect(error).to include("does not match the merge runtime")
      end
      expect(File.binread(snapshot)).to eq("snapshot sentinel")

      merged = ripr(directory, "merge", fragment, *options, environment: enabled)
      expect(JSON.parse(merged).fetch("summary")).to include("killed" => 1)
      reused = ripr(directory, *options, environment: enabled)
      expect(JSON.parse(reused).dig("run", "metrics", "reused")).to eq(1)
      changed = JSON.parse(ripr(directory, *options, environment: disabled))
      expect(changed.dig("run", "metrics")).to include("reused" => 0, "baseline_tests_run" => 1)
      expect(changed.fetch("summary")).to include("killed" => 0, "not_reached" => 1)

      ripr(directory, "merge", fragment, *options, environment: enabled)
      saved = File.binread(snapshot)
      File.write(dependency, "SHARD_MERGE_FEATURE = false\n")
      ripr(directory, "merge", fragment, *options, environment: enabled, expected: 1) do |error|
        expect(error).to include("shard plan test, Ruby, or boot inputs have changed")
      end
      expect(File.binread(snapshot)).to eq(saved)
      changed = JSON.parse(ripr(directory, *options, environment: enabled))
      expect(changed.dig("run", "metrics")).to include("reused" => 0, "baseline_tests_run" => 1)
      expect(changed.fetch("summary")).to include("killed" => 0, "not_reached" => 1)
    end
  end

  it "ignores a merged snapshot whose shard environment disagrees with its cache key" do
    in_project do |directory|
      options = %w[--operators comparison --reporter agent]
      ripr(directory, "shard-plan", "1", *options)
      ripr(directory, "--shard", "1/1", *options)
      ripr(directory, "merge", ".ripr/report/shard.json", *options)

      path = File.join(directory, ".ripr/snapshot.json")
      snapshot = JSON.parse(File.read(path))
      snapshot.fetch("shard_inputs")["environment"] = Digest::SHA256.hexdigest("different environment")
      File.write(path, JSON.generate(snapshot))

      report = JSON.parse(ripr(directory, *options))
      expect(report.dig("run", "metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
    end
  end

  it "reruns a merged baseline if an added test changes a retained Ruby dependency" do
    test = <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/sample"

      class SampleTest < Minitest::Test
        def test_adult
          require_relative "../.ripr/age"
          assert Sample.adult?(ADULT_AGE)
        end
      end
    RUBY
    in_project(test_source: test) do |directory|
      dependency = File.join(directory, ".ripr/age.rb")
      FileUtils.mkdir_p(File.dirname(dependency))
      File.write(dependency, "ADULT_AGE = 20\n")
      options = %w[--operators comparison --reporter agent]
      ripr(directory, "shard-plan", "1", *options)
      ripr(directory, "--shard", "1/1", *options)
      ripr(directory, "merge", ".ripr/report/shard.json", *options)
      warm = JSON.parse(ripr(directory, *options))
      expect(warm.fetch("summary")).to include("not_infected" => 1)
      expect(warm.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

      File.write(File.join(directory, "test/extra_test.rb"), <<~RUBY)
        require "minitest/autorun"

        class ExtraTest < Minitest::Test
          def test_prepare_age
            File.write(#{dependency.dump}, "ADULT_AGE = 18\\n")
            assert File.file?(#{dependency.dump})
          end
        end
      RUBY
      updated = JSON.parse(ripr(directory, *options))
      expect(updated.fetch("summary")).to include("killed" => 1, "not_infected" => 0)
      expect(updated.dig("run", "metrics")).to include("baseline_reused" => false, "baseline_tests_run" => 3, "reused" => 0)
      full = JSON.parse(ripr(directory, *options, "--full"))
      expect(updated.fetch("summary")).to eq(full.fetch("summary"))
    end
  end

  %w[project external].each do |location|
    context "with #{location} Ruby helpers" do
      it "rejects a stale fragment when a Ruby helper was only loaded by a mutation worker" do
        Dir.mktmpdir("ripr-shard-worker-input") do |external|
          external_helper = File.join(external, "fallback.rb")
          load_helper = location == "project" ? 'require_relative "../.ripr/fallback"' : "require #{external_helper.dump}"
          test = <<~RUBY
            require "minitest/autorun"
            require_relative "../lib/sample"

            class SampleTest < Minitest::Test
              def test_adult
                return if Sample.adult?(18)

                #{load_helper}
                refute REJECT_FALLBACK
              end
            end
          RUBY
          in_project(test_source: test) do |directory|
            helper = location == "project" ? File.join(directory, ".ripr/fallback.rb") : external_helper
            FileUtils.mkdir_p(File.dirname(helper))
            File.write(helper, "REJECT_FALLBACK = true\n")
            options = %w[--operators comparison --reporter agent]
            ripr(directory, "shard-plan", "1", *options)
            ripr(directory, "--shard", "1/1", *options)
            fragment = ".ripr/report/shard.json"
            merged = JSON.parse(ripr(directory, "merge", fragment, *options))
            expect(merged.fetch("summary")).to include("killed" => 1)
            path = File.join(directory, ".ripr/snapshot.json")
            before = File.binread(path)

            fragment_path = File.join(directory, fragment)
            saved_fragment = File.binread(fragment_path)
            File.write(fragment_path, JSON.generate(JSON.parse(saved_fragment).except("worker_load_inputs")))
            ripr(directory, "merge", fragment, *options, expected: 1) do |error|
              expect(error).to include("invalid shard worker Ruby inputs")
            end
            File.binwrite(fragment_path, saved_fragment)

            File.write(helper, "REJECT_FALLBACK = false\n")
            ripr(directory, "merge", fragment, *options, expected: 1) do |error|
              expect(error).to include("shard worker Ruby inputs have changed")
            end
            expect(File.binread(path)).to eq(before)
            refreshed = JSON.parse(ripr(directory, *options))
            expect(refreshed.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 0)
            full = JSON.parse(ripr(directory, *options, "--full"))
            expect(refreshed.fetch("summary")).to eq(full.fetch("summary")).and include("killed" => 0, "survived" => 1)
          end
        end
      end
    end
  end

  def merged_body(stdout)
    report = JSON.parse(stdout).slice("summary", "gaps", "methods", "weak_tests")
    report.fetch("gaps").each { |gap| gap.fetch("covering_tests").each { |test| test.delete("duration_ms") } }
    report
  end

  it "keeps the last merge when a different Ripr implementation reports the same version" do
    in_project do |directory|
      options = %w[--operators comparison]
      ripr(directory, "shard-plan", "1", *options)
      ripr(directory, "--shard", "1/1", *options)
      merge = %w[merge .ripr/report/shard.json --reporter json --report-dir .ripr/merged]
      outputs = %w[.ripr/merged/mutation.json .ripr/snapshot.json].map { |path| File.join(directory, path) }

      Dir.mktmpdir("ripr-other-implementation") do |other|
        %w[lib exe].each { |path| FileUtils.cp_r(File.join(root, path), other) }
        executable = File.join(other, "exe/ripr")
        ripr(directory, *merge, executable:)
        previous = outputs.map { |path| File.binread(path) }

        version = File.join(other, "lib/ripr/version.rb")
        File.write(version, File.read(version).sub("VERSION =", "VERSION ||="))
        ripr(directory, *merge, executable:, expected: 1) do |error|
          expect(error).to include("shard plan does not match the merge implementation")
        end
        expect(outputs.map { |path| File.binread(path) }).to eq(previous)
      end
    end
  end

  it "keeps the project bootstrap command in merged diagnostic suggestions" do
    test = <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/sample"
      class SampleTest < Minitest::Test
        def test_adult
          assert FIXTURE_BOOTED
          assert Sample.adult?(20)
        end
      end
    RUBY
    in_project(test_source: test) do |directory|
      boot = ".ripr/fixture boot.rb"
      FileUtils.mkdir_p(File.join(directory, ".ripr"))
      File.write(File.join(directory, boot), "FIXTURE_BOOTED = true\n")
      options = ["--operators", "comparison", "--boot", boot]
      ripr(directory, "shard-plan", "1", *options)
      ripr(directory, "--shard", "1/1", *options)

      report = ripr(directory, "merge", ".ripr/report/shard.json", "--reporter", "agent")
      gap = JSON.parse(report).fetch("gaps").fetch(0)
      rerun = Shellwords.split(gap.fetch("rerun"))
      expect(rerun).to eq(["ripr", "--only", gap.fetch("id"), "--boot", boot])
      expect(Shellwords.split(gap.fetch("accept"))).to eq(["ripr", "accept", gap.fetch("id"), "--boot", boot, "--reason", "..."])
      verified = ripr(directory, *rerun.drop(1), "--reporter", "agent")
      expect(JSON.parse(verified).fetch("gaps").fetch(0)).to include("id" => gap.fetch("id"), "kind" => "not_infected")
    end
  end

  it "rejects a changed ignored test fixture before publishing a merged result" do
    test = <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/sample"
      class SampleTest < Minitest::Test
        def test_adult
          fixture = File.open(File.expand_path("fixtures/feature.txt", __dir__))
          assert Sample.adult?(18) if fixture.read == "enabled"
        ensure
          fixture&.close
        end
      end
    RUBY
    in_project(test_source: test) do |directory|
      fixture = File.join(directory, "test/fixtures/feature.txt")
      FileUtils.mkdir_p(File.dirname(fixture))
      File.write(fixture, "enabled")
      options = %w[--operators comparison]
      ripr(directory, "shard-plan", "1", *options)
      ripr(directory, "--shard", "1/1", *options)

      File.write(fixture, "disabled")
      ripr(directory, "merge", ".ripr/report/shard.json", *options, expected: 1) do |error|
        expect(error).to include("shard plan test, Ruby, or boot inputs have changed")
      end
      expect(File).not_to exist(File.join(directory, ".ripr/snapshot.json"))
    end
  end

  {
    "shard fragment" => ["shard.json", %w[--shard 1/1]],
    "shard JSON report" => ["mutation.json", %w[--shard 1/1 --reporter json]],
    "shard profile" => ["profile.json", %w[--shard 1/1 --profile]],
    "merged HTML report" => ["index.html", %w[merge .ripr/report/shard.json --reporter html]],
    "merged JSON report" => ["mutation.json", %w[merge .ripr/report/shard.json --reporter json]]
  }.each do |output, (filename, arguments)|
    it "preserves a test fixture that would be replaced by a #{output}" do
      test = <<~RUBY
        require "minitest/autorun"
        require_relative "../lib/sample"
        class SampleTest < Minitest::Test
          def test_adult
            fixture = File.open(File.expand_path("fixtures/#{filename}", __dir__))
            assert Sample.adult?(18) if fixture.read == "enabled"
          ensure
            fixture&.close
          end
        end
      RUBY
      in_project(test_source: test) do |directory|
        fixture = File.join(directory, "test/fixtures", filename)
        FileUtils.mkdir_p(File.dirname(fixture))
        File.write(fixture, "enabled")
        options = %w[--operators comparison]
        preparation = options + (arguments.include?("--profile") ? ["--profile"] : [])
        ripr(directory, "shard-plan", "1", *preparation)
        ripr(directory, "--shard", "1/1", *preparation)
        ripr(directory, "merge", ".ripr/report/shard.json", "--reporter", "json", *options)
        saved = %w[.ripr/snapshot.json .ripr/report/shard.json .ripr/report/mutation.json]
        saved << ".ripr/report/profile.json" if preparation.include?("--profile")
        before = saved.to_h do |path|
          absolute = File.join(directory, path)
          [absolute, File.binread(absolute)]
        end

        stdout = ripr(directory, *arguments, "--report-dir", "test/fixtures", *options, expected: 1) do |error|
          expect(error).to include("cannot replace")
        end
        expect(stdout).to be_empty
        expect(Dir.children(File.dirname(fixture))).to eq([filename])
        expect(File.binread(fixture)).to eq("enabled")
        before.each { |path, contents| expect(File.binread(path)).to eq(contents) }
      end
    end
  end

  it "preserves the last merge if an ignored source changes or becomes a directory" do
    in_project do |directory|
      source = File.join(directory, ".ripr/generated.rb")
      FileUtils.mkdir_p(File.dirname(source))
      File.write(source, "module Generated; def self.ready?(value) = value >= 18; end\n")
      selection = %w[--operators comparison lib/sample.rb .ripr/generated.rb]
      ripr(directory, "shard-plan", "1", *selection)
      ripr(directory, "--shard", "1/1", *selection)

      merge = %w[merge .ripr/report/shard.json --reporter json --report-dir .ripr/merged]
      ripr(directory, *merge)
      outputs = %w[.ripr/merged/mutation.json .ripr/snapshot.json].map { |path| File.join(directory, path) }
      previous = outputs.map { |path| File.binread(path) }
      expect(JSON.parse(previous.first).fetch("files")).to have_key(".ripr/generated.rb")

      File.write(source, "module Generated; def self.ready?(value) = value >= 20; end\n")
      ripr(directory, *merge, expected: 1) do |error|
        expect(error.lines).to include("ripr: shard source has changed: .ripr/generated.rb\n")
      end
      expect(outputs.map { |path| File.binread(path) }).to eq(previous)

      File.unlink(source)
      Dir.mkdir(source)
      ripr(directory, *merge, expected: 1) do |error|
        expect(error.lines).to include("ripr: shard source must be a regular file: .ripr/generated.rb\n")
      end
      expect(outputs.map { |path| File.binread(path) }).to eq(previous)
    end
  end

  it "accepts a valid empty diff and rejects malformed merge metadata before publishing" do
    in_project do |directory|
      plan_path = File.join(directory, ".ripr/shard-plan.json")
      parts = %w[.ripr/part-1/shard.json .ripr/part-2/shard.json]
      report = File.join(directory, ".ripr/merged/mutation.json")
      snapshot = File.join(directory, ".ripr/snapshot.json")
      comparison = %w[--operators comparison]
      merge = ["merge", *parts, "--reporter", "agent-v2", "--reporter", "json", "--report-dir", ".ripr/merged", *comparison]
      produce = lambda do |*selection|
        ripr(directory, "shard-plan", "2", *comparison, *selection)
        parts.each_with_index do |part, index|
          ripr(directory, "--shard", "#{index + 1}/2", "--report-dir", File.dirname(part), *comparison, *selection)
        end
        File.binread(plan_path)
      end

      empty = produce.call("--since", "HEAD")
      File.write(snapshot, "snapshot sentinel")
      merged = JSON.parse(ripr(directory, *merge))
      expect(merged.fetch("run")).to include("since" => "HEAD", "framework" => nil)
      expect(merged.dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => 0)
      expect(merged.fetch("summary")).to include("killed" => 0, "survived" => 0)
      expect(File.binread(snapshot)).to eq("snapshot sentinel")

      reject = lambda do |plan, message|
        prior = [report, snapshot].map { |path| File.binread(path) }
        bytes = JSON.generate(plan)
        File.binwrite(plan_path, bytes)
        digest = Digest::SHA256.hexdigest(bytes)
        parts.each do |part|
          path = File.join(directory, part)
          fragment = JSON.parse(File.binread(path))
          File.binwrite(path, JSON.generate(fragment.merge("plan_digest" => digest)))
        end
        ripr(directory, *merge, expected: 1) { |error| expect(error.lines).to include("ripr: #{message}\n") }
        expect([report, snapshot].map { |path| File.binread(path) }).to eq(prior)
      end

      [[%w[report run metrics baseline_tests_run], -1], [%w[report run framework], ""],
       [%w[report run since], 42], [%w[report static], -1]].each do |keys, value|
        plan = JSON.parse(empty)
        plan.dig(*keys[0...-1])[keys.last] = value
        reject.call(plan, "invalid shard report context")
      end
      missing_cache = JSON.parse(empty)
      missing_cache.delete("cache")
      reject.call(missing_cache, "invalid shard report context (KeyError)")
      missing_implementation = JSON.parse(empty)
      missing_implementation.fetch("identity").delete("implementation")
      reject.call(missing_implementation, "invalid shard report context (KeyError)")

      invalid_sources = JSON.parse(empty)
      invalid_sources.fetch("identity")["sources"] = []
      reject.call(invalid_sources, "invalid shard plan metadata")

      mixed = JSON.parse(produce.call)
      merged = JSON.parse(ripr(directory, *merge))
      expect(merged.dig("run", "framework")).to eq("minitest")
      cache = mixed.fetch("cache")
      invalid_hashes = cache.fetch("test_hashes").merge("test/missing_test.rb" => "invalid digest")
      [nil, cache.merge("env_hash" => "invalid digest"), cache.merge("test_hashes" => invalid_hashes)].each do |invalid|
        reject.call(mixed.merge("cache" => invalid), "invalid shard cache context")
      end
    end
  end

  it "aggregates all verdicts and rebuilds the cache before applying the project gate" do
    in_project do |directory|
      ripr(directory, "shard-plan", "2")
      parts = [2, 1].map do |index|
        path = ".ripr/part-#{index}"
        output = ripr(directory, "--shard", "#{index}/2", "--report-dir", path, "--reporter", "agent-v2")
        expect(JSON.parse(output).dig("run", "metrics", "baseline_tests_run")).to eq(0)
        File.join(path, "shard.json")
      end
      snapshot = File.join(directory, ".ripr/snapshot.json")
      expect(File).not_to exist(snapshot)
      merged = ripr(directory, "merge", *parts, "--reporter", "agent-v2", "--reporter", "json",
                    "--report-dir", ".ripr/merged", "--fail-on-survived", expected: 2)
      expect(JSON.parse(merged).dig("run", "metrics", "baseline_tests_run")).to eq(2)
      records = JSON.parse(File.read(snapshot)).fetch("mutants")
      expect(records.values.map { |result| result.fetch("status") }.uniq).to include("killed", "not_reached")

      cached = ripr(directory, "--reporter", "agent-v2")
      expect(JSON.parse(cached).dig("run", "metrics")).to include("baseline_tests_run" => 0, "reused" => records.size)
      expect(merged_body(cached)).to eq(merged_body(merged))
      ordinary = ripr(directory, "--full", "--reporter", "agent-v2", "--reporter", "json", "--report-dir", ".ripr/ordinary")
      expect(merged_body(ordinary)).to eq(merged_body(merged))
      assert_mte_matches(directory, "merged", "ordinary")
    end
  end

  it "reuses merged results after an edit like the results of one run" do
    in_project do |directory|
      snapshot = File.join(directory, ".ripr/snapshot.json")
      source = File.join(directory, "lib/sample.rb")
      edited = File.read(source).sub("price * 0.9", "price * 0.8")

      ripr(directory, "shard-plan", "2")
      parts = [1, 2].map do |index|
        ripr(directory, "--shard", "#{index}/2", "--report-dir", ".ripr/part-#{index}")
        ".ripr/part-#{index}/shard.json"
      end
      ripr(directory, "merge", *parts)
      merged = Ripr::Snapshot.new(snapshot).read
      ripr(directory, "--full")
      reports = [merged, Ripr::Snapshot.new(snapshot).read].map do |results|
        File.write(source, edited)
        Ripr::Snapshot.new(snapshot).write(results)
        JSON.parse(ripr(directory, "--reporter", "agent-v2"))
      end
      reused = reports.map { |report| report.dig("run", "metrics", "reused") }
      expect(reused).to all(be_positive).and(all(eq(reused.last)))
      full = JSON.parse(ripr(directory, "--full", "--reporter", "agent-v2"))
      merged_summary, summary = reports.map { |report| report.fetch("summary") }
      expect(merged_summary).to eq(summary)
      expect(summary).to include(full.fetch("summary").slice("killed", "survived", "not_reached", "error", "score"))
    end
  end

  it "rejects results after the checkout changes and preserves the last merge" do
    in_project do |directory|
      ripr(directory, "shard-plan", "2")
      parts = (1..2).map do |index|
        path = ".ripr/part-#{index}"
        ripr(directory, "--shard", "#{index}/2", "--report-dir", path)
        File.join(path, "shard.json")
      end
      merge = ["merge", *parts, "--reporter", "agent-v2", "--reporter", "json", "--report-dir", ".ripr/merged"]
      expect(JSON.parse(ripr(directory, *merge)).dig("summary", "killed")).to be_positive
      paths = %w[.ripr/merged/mutation.json .ripr/snapshot.json].map { |path| File.join(directory, path) }
      previous = paths.map { |path| File.binread(path) }

      File.write(File.join(directory, ".gitignore"), "\n", mode: "a")
      ripr(directory, *merge, expected: 1) do |error|
        expect(error.lines).to include("ripr: shard merge requires a clean Git worktree\n")
      end
      expect(paths.map { |path| File.binread(path) }).to eq(previous)

      _, error, status = Open3.capture3("git", "-c", "user.name=Ripr", "-c", "user.email=ripr@example.test",
                                        "-c", "maintenance.auto=false", "commit", "-qam", "update ignore file", chdir: directory)
      expect(status).to be_success, error
      ripr(directory, *merge, expected: 1) do |merge_error|
        expect(merge_error.lines).to include("ripr: shard plan does not match the merge checkout\n")
      end
      expect(paths.map { |path| File.binread(path) }).to eq(previous)
    end
  end

  it "keeps the existing snapshot and reports when a shard is missing" do
    in_project do |directory|
      ripr(directory, "shard-plan", "2")
      ripr(directory, "--shard", "1/2", "--report-dir", ".ripr/part")
      snapshot = File.join(directory, ".ripr/snapshot.json")
      output = File.join(directory, ".ripr/part/mutation.json")
      File.write(snapshot, "snapshot sentinel")
      File.write(output, "report sentinel")

      ripr(directory, "merge", ".ripr/part/shard.json", "--reporter", "json", "--report-dir", ".ripr/part", expected: 1) do |error|
        expect(error).to include("missing shard results")
      end
      expect(File.binread(snapshot)).to eq("snapshot sentinel")
      expect(File.binread(output)).to eq("report sentinel")

      ripr(directory, "--shard", "2/2", "--report-dir", ".ripr/other")
      FileUtils.cp(File.join(directory, ".ripr/part/shard.json"), output)
      original = File.binread(output)
      ripr(directory, "merge", ".ripr/part/mutation.json", ".ripr/other/shard.json", "--reporter", "json",
           "--report-dir", ".ripr/part", expected: 1) do |error|
        expect(error).to include("shard merge outputs cannot replace their inputs")
      end
      expect(File.binread(output)).to eq(original)
      expect(File.binread(snapshot)).to eq("snapshot sentinel")
    end
  end

  it "prevents merged reports from replacing sources, boot settings, and required Ruby files through hard links" do
    files = {
      ".ripr/unloaded.rb" => "module Dormant; def self.reached?(age) = age >= 1; end\n",
      "config/local.yml" => "enabled: true\n",
      ".ripr/loaded.rb" => "CHECK_BOUNDARY = true\n",
      ".ripr/late.rb" => "# Loaded by the baseline\n",
      ".ripr/worker.rb" => "# Loaded by a mutation worker\n"
    }
    test = <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/sample"
      require_relative "../.ripr/loaded"

      class SampleTest < Minitest::Test
        def test_adult
          eligible = Sample.adult?(18)
          require_relative "../.ripr/worker" unless eligible
          assert eligible if CHECK_BOUNDARY
        end

        def test_other = require_relative("../.ripr/late")
      end
    RUBY
    in_project(test_source: test, files:) do |directory|
      options = %w[--operators comparison lib/sample.rb .ripr/unloaded.rb]
      ripr(directory, "shard-plan", "1", *options)
      ripr(directory, "--shard", "1/1", *options)
      plan = JSON.parse(File.read(File.join(directory, ".ripr/shard-plan.json"))).fetch("identity")
      root = File.realpath(directory)
      expect(plan.fetch("sources").keys).to include(".ripr/unloaded.rb")
      expect(plan.dig("inputs", "boot_inputs").keys).to include("config/local.yml")
      expect(plan.fetch("loaded_features").keys).to include(File.join(root, ".ripr/loaded.rb"))
      expect(plan.fetch("test_load_inputs").keys).to include(File.join(root, ".ripr/late.rb"))
      fragment = JSON.parse(File.read(File.join(directory, ".ripr/report/shard.json")))
      expect(fragment.fetch("worker_load_inputs").keys).to include(File.join(root, ".ripr/worker.rb"))
      expect(fragment.fetch("worker_load_inputs")).not_to have_key(File.join(root, ".ripr/late.rb"))

      report_dir = ".ripr/guarded"
      FileUtils.mkdir_p(File.join(directory, report_dir))
      output = File.join(directory, report_dir, "mutation.json")
      files.each do |name, contents|
        input = File.join(directory, name)
        File.link(input, output)
        stdout = ripr(directory, "merge", ".ripr/report/shard.json", "--reporter", "json", "--report-dir", report_dir,
                      expected: 1) do |error|
          expect(error).to include("shard merge outputs cannot replace their inputs")
        end
        expect(stdout).to be_empty
        expect(File).to be_identical(input, output)
        expect(File.binread(input)).to eq(contents)
        File.unlink(output)
      end
    end
  end

  it "preserves complete shard inputs when HTML or snapshot output would replace them" do
    in_project do |directory|
      ripr(directory, "shard-plan", "2")
      parts = (1..2).map do |index|
        path = ".ripr/part-#{index}"
        ripr(directory, "--shard", "#{index}/2", "--report-dir", path)
        File.join(path, "shard.json")
      end
      originals = parts.to_h { |path| [path, File.binread(File.join(directory, path))] }
      output = File.join(directory, ".ripr/merged")
      FileUtils.mkdir_p(output)
      File.link(File.join(directory, parts.first), File.join(output, "index.html"))

      ripr(directory, "merge", *parts, "--reporter", "html", "--report-dir", ".ripr/merged", expected: 1) do |error|
        expect(error).to include("shard merge outputs cannot replace their inputs")
      end
      originals.each { |path, content| expect(File.binread(File.join(directory, path))).to eq(content) }

      snapshot = ".ripr/snapshot.json"
      FileUtils.cp(File.join(directory, parts.first), File.join(directory, snapshot))
      ripr(directory, "merge", snapshot, parts.last, "--reporter", "agent-v2", expected: 1) do |error|
        expect(error).to include("shard merge outputs cannot replace their inputs")
      end
      expect(File.binread(File.join(directory, snapshot))).to eq(originals.fetch(parts.first))
      originals.each { |path, content| expect(File.binread(File.join(directory, path))).to eq(content) }
    end
  end

  def assert_mte_matches(directory, left, right)
    reports = [left, right].map do |folder|
      report = JSON.parse(File.binread(File.join(directory, ".ripr", folder, "mutation.json")))
      report.fetch("files").each_value { |data| data.fetch("mutants").sort_by! { |mutant| mutant.fetch("id") } }
      report
    end
    expect(reports.first).to eq(reports.last)
  end
end
