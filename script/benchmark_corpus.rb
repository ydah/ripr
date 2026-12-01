# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../lib/ripr/core/classifier"

module BenchmarkCorpus
  ROOT = File.expand_path("..", __dir__)
  WORKLOADS = [
    { repository: "halostatue/diff-lcs", revision: "aca4bd72c80231e0646071ad533c65820a4ecc93",
      file: "lib/diff/lcs/change.rb", line: "      (action == other.action) and", framework: "rspec", tests: "spec/**/*_spec.rb" },
    { repository: "tzinfo/tzinfo", revision: "d5893c99bbcd842af86023f02a84fac1659b3031",
      file: "lib/tzinfo/timestamp.rb",
      line: "      raise RangeError, 'sub_second must be >= 0 and < 1' if sub_second < 0 || sub_second >= 1",
      framework: "minitest", tests: "test/tc_timestamp{,_with_offset}.rb" },
    { repository: "liufengyun/hashdiff", revision: "d6ac7e74ee5b362e067e27312ec7545c7845ce45",
      file: "lib/hashdiff/util.rb", line: "    (1 - diffs / (count_a + count_b).to_f) >= opts[:similarity]",
      framework: "rspec", tests: "spec/**/*_spec.rb" },
    { repository: "basecamp/fizzy", revision: "0ecbccecdd76fe8f1850da4c5233998dfd148ea6",
      file: "app/models/assignment.rb", line: "      if card.assignments.count >= LIMIT",
      framework: "minitest", tests: "test/models/{assignment,card,comment}_test.rb", rails: true }
  ].freeze

  module_function

  def prepare(workload, workspace, gemfile)
    repository = workload.fetch(:repository)
    project = File.basename(repository)
    directory = File.join(workspace, project)
    archive = "#{directory}.tar.gz"
    revision = workload.fetch(:revision)
    FileUtils.mkdir_p(directory)
    system("curl", "-fsSL", "--retry", "3", "-o", archive, "https://codeload.github.com/#{repository}/tar.gz/#{revision}", exception: true)
    system("tar", "-xzf", archive, "--strip-components=1", "-C", directory, exception: true)

    file = workload.fetch(:file)
    system("git", "init", "-q", chdir: directory, exception: true)
    system("git", "add", "--", file, chdir: directory, exception: true)
    system("git", "-c", "user.name=Ripr", "-c", "user.email=ripr@example.com", "commit", "-qm", revision, chdir: directory, exception: true)

    env = { "BUNDLE_GEMFILE" => gemfile }
    if workload[:rails]
      app_gemfile = File.join(directory, "Gemfile")
      File.write(app_gemfile, "\ngem \"ripr\", path: #{ROOT.dump}, require: false\n", mode: "a")
      env.merge!("BUNDLE_GEMFILE" => app_gemfile, "RAILS_ENV" => "test", "DATABASE_ADAPTER" => "sqlite", "PARALLEL_WORKERS" => "1")
      system(env, "bundle", "install", "--jobs", "4", chdir: directory, exception: true)
      system(env, "bundle", "exec", "rails", "db:prepare", chdir: directory, exception: true)
    end

    [directory, env]
  end

  def ripr_command(workload, *options)
    command = ["bundle", "exec", "ripr", "run", *options,
               "--framework", workload.fetch(:framework), "--tests", workload.fetch(:tests)]
    command << "--rails" if workload[:rails]
    command
  end

  def timing_config(workload, directory, env)
    command = ripr_command(workload, "--profile", "--reporter", "agent", "--jobs", "1", "--operators", "comparison")
    file = workload.fetch(:file)
    line = workload.fetch(:line)
    { "project" => File.basename(directory), "tool" => "ripr", "directory" => directory, "format" => "ripr", "file" => file,
      "before" => "#{line}\n", "after" => "#{line} # benchmark edit\n", "caches" => [".ripr"], "timeout_seconds" => 180,
      "profile" => ".ripr/report/profile.json", "exit_codes" => [0], "samples" => 5, "env" => env,
      "full" => command + ["--full", file], "incremental" => command + ["--since", "HEAD", file] }
  end

  def verify(result)
    raise "#{result.fetch('project')}: #{result.fetch('blocked')}" if result.key?("blocked")

    result.fetch("full").each do |run|
      profile = run.fetch("profile")
      raise "#{result.fetch('project')}: empty cold baseline" unless profile.fetch("baseline").fetch("tests_run").positive?
      raise "#{result.fetch('project')}: no comparison mutants exercised" unless profile.fetch("mutations").fetch("attempted").positive?
    end
    %w[full incremental].each do |phase|
      result.fetch(phase).each do |run|
        counts = run.fetch("summary").fetch("counts")
        unless run.fetch("summary").fetch("total").positive? && counts.fetch("error").zero? && counts.fetch("timeout").zero?
          raise "#{result.fetch('project')} #{phase}: #{counts.inspect}"
        end
      end
    end
  end

  def with_workspace
    Dir.mktmpdir("ripr-corpus-") do |workspace|
      gemfile = File.join(workspace, "Gemfile")
      File.write(gemfile, <<~GEMFILE)
        source "https://rubygems.org"
        gem "ripr", path: #{ROOT.dump}, require: false
        gem "rspec", "3.13.2", require: false
        gem "rspec-core", "3.13.7", require: false
        gem "rspec-expectations", "3.13.6", require: false
        gem "rspec-mocks", "3.13.9", require: false
        gem "rspec-support", "3.13.8", require: false
        gem "diff-lcs", "1.6.2", require: false
        gem "minitest", "6.0.6", require: false
        gem "concurrent-ruby", "1.3.8", require: false
      GEMFILE
      system({ "BUNDLE_GEMFILE" => gemfile }, "bundle", "install", chdir: workspace, exception: true)
      yield workspace, gemfile
    end
  end

  def run(destination)
    with_workspace do |workspace, gemfile|
      configs = WORKLOADS.map do |workload|
        directory, env = prepare(workload, workspace, gemfile)
        timing_config(workload, directory, env)
      end
      manifest = File.join(workspace, "manifest.json")
      comparison = File.join(workspace, "comparison.json")
      File.write(manifest, JSON.generate(configs))
      system(RbConfig.ruby, File.join(__dir__, "compare_benchmarks.rb"), manifest, comparison, exception: true)
      results = JSON.parse(File.read(comparison))
      results.zip(WORKLOADS, configs).each do |result, workload, config|
        verify(result)
        result.merge!(workload.slice(:repository, :revision, :tests))
        next if workload[:rails]

        warn "#{result.fetch('project')} disabled instrumentation overhead"
        output, error, status = Open3.capture3(
          config.fetch("env"), "bundle", "exec", "ruby", File.join(__dir__, "benchmark.rb"),
          workload.fetch(:framework), workload.fetch(:tests), chdir: config.fetch("directory")
        )
        raise "#{result.fetch('project')} disabled overhead: #{error}\n#{output}" unless status.success?

        result["instrumentation"] = JSON.parse(output)
      end
      write_result(destination, "projects" => results)
    end
  end

  def diagnostics(destination)
    with_workspace do |workspace, gemfile|
      results = WORKLOADS.map do |workload|
        directory, env = prepare(workload, workspace, gemfile)
        project = File.basename(directory)
        warn "#{project} diagnostic guidance"
        command = ripr_command(workload, "--full", "--profile", "--reporter", "agent-v2", "--jobs", "2", "--timeout-base", "15000")
        output, error, status = Open3.capture3(env.merge("LC_ALL" => "C", "LANG" => "C", "CI_PROGRESS_BAR" => "0"),
                                               *command, workload.fetch(:file), chdir: directory)
        raise "#{project} diagnostics: #{error}\n#{output}" unless status.success?

        diagnostic_result(project, JSON.parse(output)).merge(workload.slice(:repository, :revision, :file, :framework, :tests))
      end
      fraction = results.sum { |result| result.fetch("guided").fdiv(result.fetch("survivors")) } / results.length
      write_result(destination, "guidance_mean" => fraction, "projects" => results)
    end
  end

  def diagnostic_result(project, report)
    raise "#{project}: expected a ripr.agent/v2 report" unless report.fetch("schema") == "ripr.agent/v2"

    baseline_tests = report.fetch("run").fetch("metrics").fetch("baseline_tests_run")
    raise "#{project}: empty diagnostic baseline" unless baseline_tests.positive?

    summary = report.fetch("summary")
    unless summary.fetch("timeout").zero? && summary.fetch("error").zero?
      raise "#{project}: diagnostic run has #{summary.fetch('timeout')} timeouts and #{summary.fetch('error')} errors"
    end

    gaps = report.fetch("gaps")
    stages = Ripr::Core::Classifier::SURVIVORS
    unless gaps.length.positive? && gaps.length == summary.fetch("survived") && gaps.all? { |gap| stages.include?(gap.fetch("stage")) }
      raise "#{project}: inconsistent or empty diagnostic survivors"
    end

    guided = gaps.count do |gap|
      next false if gap.fetch("stage") == "not_detected"

      inputs = [gap["suggested_inputs"], gap.dig("comparison_inputs", "values"), gap.dig("branch_condition", "patterns")]
      change = gap["propagation"]
      inputs.compact.any? { |values| !values.empty? } || (change && change.fetch("original") != change.fetch("mutant"))
    end
    { "project" => project, "baseline_tests" => baseline_tests, "survivors" => gaps.length, "guided" => guided,
      "summary" => summary, "gaps" => gaps }
  end

  def write_result(destination, result)
    commit, status = Open3.capture2("git", "rev-parse", "HEAD", chdir: ROOT)
    raise "Cannot identify the benchmarked ripr revision" unless status.success?

    FileUtils.mkdir_p(File.dirname(destination))
    File.write(destination, JSON.pretty_generate({ "commit" => commit.strip, "ruby" => RUBY_DESCRIPTION }.merge(result)))
  end

  def sparkline(values)
    minimum, maximum = values.minmax
    bars = "▁▂▃▄▅▆▇█"
    values.map { |value| bars[maximum == minimum ? 3 : (7 * (value - minimum) / (maximum - minimum)).round] }.join
  end

  def trend(paths)
    history = paths.map { |path| JSON.parse(File.read(path)) }
    current = history.last
    puts "## Benchmark trend\n\n"
    puts "Runs from oldest to newest are #{history.map { |run| "`#{run.fetch('commit')[0, 7]}`" }.join(' → ')}.\n\n"
    puts "Each chart uses its own range. Cold and edited values are median wall seconds. Disabled overhead is a fraction.\n\n"
    puts "| Project | Metric | Recent runs | Range | Latest |", "| --- | --- | --- | ---: | ---: |"
    current.fetch("projects").each do |project|
      name = project.fetch("project")
      scope = project.values_at("project", "revision", "file", "tests")
      matching = history.map do |run|
        run.fetch("projects").find { |entry| entry.values_at("project", "revision", "file", "tests") == scope }
      end
      metrics = { "Cold" => ->(run) { run["full_median_seconds"] }, "Edited" => ->(run) { run["incremental_median_seconds"] },
                  "Disabled overhead" => ->(run) { run.dig("instrumentation", "disabled_overhead") } }
      metrics.each do |label, metric|
        values = matching.compact.filter_map(&metric)
        next if values.empty?

        range = values.minmax.map { |value| format("%.4f", value) }.join("–")
        puts "| #{name} | #{label} | #{sparkline(values)} | #{range} | #{format('%.4f', values.last)} |"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  command, *arguments = ARGV
  case command
  when "run"
    abort "Usage: ruby script/benchmark_corpus.rb run OUTPUT.json" unless arguments.size == 1

    BenchmarkCorpus.run(File.expand_path(arguments.first))
  when "diagnostics"
    abort "Usage: ruby script/benchmark_corpus.rb diagnostics OUTPUT.json" unless arguments.size == 1

    BenchmarkCorpus.diagnostics(File.expand_path(arguments.first))
  when "trend"
    abort "Usage: ruby script/benchmark_corpus.rb trend OLDEST.json ... NEWEST.json" if arguments.empty?

    BenchmarkCorpus.trend(arguments)
  else
    abort "Usage: ruby script/benchmark_corpus.rb {run|diagnostics} OUTPUT.json | trend RESULTS.json ..."
  end
end
