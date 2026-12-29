# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"
require "time"
require "tmpdir"
require_relative "../git"
require_relative "../snapshot"
require_relative "../literal_products"
require_relative "../core/reuse_planner"
require_relative "method_exits"
require_relative "test_declarations"

module Ripr
  module Engine
    class ResultCache
      RUBY_LIBRARY_DIRS = %w[rubylibdir rubyarchdir sitelibdir sitearchdir vendorlibdir vendorarchdir].freeze
      SCOPE_SETTINGS = %i[include exclude tests framework operators arid_callees samples seed static boot rails].freeze
      STARTED_AT = Time.now
      OUTPUT_PATHS = %r{(?:\A|/)(?:log|tmp)/|\.log\z}
      DATA_DIRECTORIES = %w[bin config data db exe locales templates].freeze
      # Ruby files count through the sources and the loaded files. Tests of Ruby code rarely depend on front-end code. Tests
      # write to databases.
      NOT_DATA = %r{\.rb\z|\Aapp/(?:assets|javascript)/|\.sqlite3?(?:-\w+)?\z}
      # Workers have their own temporary directories inside this one. A path can use the real name of the directory or a link to it.
      TEMPORARY_DIRECTORY = File.realpath(Dir.tmpdir)
      TEMPORARY_PREFIXES = [Dir.tmpdir, TEMPORARY_DIRECTORY].uniq.map { |path| "#{path}/" }.freeze
      private_constant :RUBY_LIBRARY_DIRS, :SCOPE_SETTINGS, :STARTED_AT, :OUTPUT_PATHS, :DATA_DIRECTORIES, :NOT_DATA,
                       :TEMPORARY_DIRECTORY, :TEMPORARY_PREFIXES

      attr_reader :scope, :env_hash, :baseline_env_hash, :source_hash, :test_hashes, :previous, :graph, :reuse_hash, :graph_context,
                  :changed_inputs

      def initialize(config, sources:, test_files:, framework:, method_hashes:, test_ids:, probe_sites:, graph: nil, load_dependencies: nil,
                     paths: [], shared_baseline: false, environment_hash: nil, environment_digests: {}, boot_digest: nil, setup_inputs: {})
        @config = config
        @environment_hash = environment_hash
        @method_hashes = method_hashes
        # The other hashes decide what is still valid. The scope only separates runs that cannot reuse the results of each other.
        @scope = digest([paths.sort, config.to_h.slice(*SCOPE_SETTINGS)])
        @snapshot = Snapshot.new(scope: @scope)
        @repeated_baseline = (config[:baseline_runs] || 1) > 1
        booted = config[:boot] || config[:rails]
        @load_inputs_stable = setup_inputs.values.all?(String)
        @setup_inputs = setup_inputs
        @hashed_paths = (sources.keys + test_files).map { |path| File.expand_path(path) }
        cacheable = @load_inputs_stable && (!booted || (boot_digest && !shared_baseline))
        @previous = config[:full] || !cacheable || shared_baseline || @repeated_baseline ? {} : read_previous
        @previous = {} if @previous.key?("shard_inputs") && !matching_shard_inputs?(@previous["shard_inputs"])
        recorded = @previous
        @previous = {} if !@previous.empty? && !self.class.current_load_inputs?(@previous["test_load_inputs"])
        discard_stale_worker_results
        @source_hash = digest(sources.sort.to_h.transform_values { |source| Digest::SHA256.hexdigest(source) })
        @test_hashes = test_files.sort.to_h { |path| [path, Digest::SHA256.file(path).hexdigest] }
        @test_setup_inputs = test_setup_inputs(framework)
        lockfiles = %w[Gemfile.lock .rspec .rspec-local]
        if framework == "rspec"
          lockfiles << File.join(Dir.home, ".rspec")
          lockfiles << File.join(File.expand_path(ENV.fetch("XDG_CONFIG_HOME", "~/.config")), "rspec", "options")
        end
        project_root = "#{Dir.pwd}/"
        lockfiles << Bundler.default_lockfile.to_s.delete_prefix(project_root) if defined?(Bundler) && ENV["BUNDLE_GEMFILE"]
        required = self.class.required_features(project_root)
        observed = setup_inputs.transform_keys { |path| path.delete_prefix(project_root) }
        files = Dir.glob("{test,spec}/**/*")
        files = files - test_outputs(files, framework) + data_files(sources)
        auxiliary = (files + lockfiles + (required.keys - sources.keys) + observed.keys).uniq.select do |path|
          File.file?(path) && !test_files.include?(path)
        end
        dependencies = auxiliary.sort.to_h do |path|
          checksum = observed.fetch(path) do
            required.key?(path) ? Snapshot.feature_fingerprint(path) : Digest::SHA256.file(path).hexdigest
          end
          [path, checksum]
        end
        settings = config.to_h.slice(:operators, :arid_callees, :tests, :samples, :seed, :static)
        context = [VERSION, RUBY_ENGINE, RUBY_VERSION, RUBY_PLATFORM, Prism::VERSION, framework,
                   settings, dependencies, @test_setup_inputs, ENV.fetch("RIPR_LOADER", nil), ENV.fetch("SPEC_OPTS", nil),
                   environment_hash]
        context << boot_digest if booted && !shared_baseline
        # Tests that share files or ports can give wrong results in parallel, so a run with one worker does not reuse those.
        limits = [config[:timeout], config[:jobs] == 1,
                  config[:verify_not_infected], config[:verify_killed], config[:call_graph_reuse], config[:typecheck]]
        execution = [@test_hashes, test_ids.sort, *limits]
        @inputs = named_inputs(settings, dependencies, limits, boot_digest).merge(environment_digests.transform_keys { |name| "$#{name}" })
        @changed_inputs = changes_since(recorded)
        @baseline_env_hash = digest([context, probe_sites.sort, @source_hash])
        # Without the tests, because an edit of a test does not change the results of mutations that only other tests reach.
        @reuse_hash = digest([@baseline_env_hash, limits])
        @env_hash = digest([@baseline_env_hash, execution])
        if cacheable && graph&.structure_hash && (load_signature = graph.signature(load_dependencies))
          @graph = graph
          @graph_context = digest([context, limits, graph.structure_hash, load_signature.sort])
        end
      end

      def result_for(mutant, probe: nil)
        return if @config[:full] || @config[:reach_map] || !@config[:only].empty?

        record = @previous.fetch("mutants", {})[mutant.fetch("full_id")]
        return if @config[:verify_not_infected] && record.is_a?(Hash) && record["status"] == "not_infected"
        return if @config[:verify_killed] && record.is_a?(Hash) && record["status"] == "killed"

        return if @config[:kill_matrix] && record.is_a?(Hash) && record["status"] == "killed" && !record.key?("killers")

        return if record.is_a?(Hash) && record["undiagnosed"]

        return if @moved && !same_observations?(record, mutant, probe)

        env_hash = same_coverage?(record, mutant) ? record["env_hash"] : @env_hash
        exact = Core::ReusePlanner.reusable?(record, mutant, env_hash:, test_hashes: @test_hashes)
        return unless exact || reusable_graph?(record, mutant, probe)
        return unless valid_record?(record)

        result = record.merge(mutant, "reused" => true)
        result.delete("branch_condition") unless mutant.key?("branch_condition")
        if !exact && Core::Classifier::PROPAGATION.include?(result["status"])
          result.delete("propagation")
          result.delete("literal_product")
          result.delete("constant_condition")
          result["status"] = "not_detected"
        end
        result
      end

      def previous_killer(mutant, ids, tests)
        records = (@kill_history ||= kill_history(tests)).fetch(mutant.fetch("site"), [])
        candidates = records.select { |record| ids.include?(record.fetch("killed_by")) }
        exact = candidates.find { |record| record.fetch("full_id") == mutant.fetch("full_id") }
        latest = exact || candidates.max_by do |record|
          timestamp = record["recorded_at"]
          [timestamp.is_a?(String) ? timestamp : "", record.fetch("full_id")]
        end
        latest&.fetch("killed_by")
      end

      # The test that detected this mutation in an earlier run of the same method body.
      def lost_killer(mutant)
        record = @previous.fetch("mutants", {})[mutant.fetch("full_id")]
        return unless record.is_a?(Hash) && record["method_hash"] == mutant.fetch("method_hash")

        record["status"] == "killed" ? record["killed_by"] : record["previously_killed_by"]
      end

      def test_load_inputs_changed?(fresh)
        combined = @previous.fetch("test_load_inputs").merge(fresh) { |_path, before, after| before if before == after }
        return true unless self.class.current_load_inputs?(combined)

        @previous.key?("shard_inputs") && !matching_shard_inputs?(@previous.fetch("shard_inputs"))
      end

      # The files that make the results of this run useless for the next one, because their content at load time is unknown.
      def lost_inputs(*inputs)
        [@setup_inputs, *inputs].flat_map { |files| files.reject { |_path, checksum| checksum }.keys }.uniq.sort
      end

      def discard_previous
        @previous = {}
      end

      def discard_stale_worker_results
        return if self.class.current_load_inputs?(@previous.fetch("worker_load_inputs", {}))

        @previous = @previous.except("mutants", "worker_load_inputs")
      end

      def write(results, baseline, metrics, test_load_inputs: {}, worker_load_inputs: {})
        return if @repeated_baseline

        records = @previous.fetch("mutants", {}).select do |id, record|
          method_hash = @method_hashes[id]
          current = record["env_hash"] == @env_hash || record["reuse_hash"] == @reuse_hash ||
                    (@graph_context && record["graph_context"] == @graph_context)
          method_hash && current && record["method_hash"] == method_hash && valid_record?(record)
        end
        if !records.empty? || results.any? { |result| result["reused"] }
          worker_load_inputs = self.class.merge_load_inputs!(@previous.fetch("worker_load_inputs", {}).dup, worker_load_inputs)
        end
        results.each do |result|
          next if result.fetch("status") == "pending"

          records[result.fetch("full_id")] = self.class.snapshot_record(
            result, baseline,
            env_hash: @env_hash, test_hashes: @test_hashes, reuse_hash: @reuse_hash, graph_context: @graph_context
          )
        end
        snapshot = @previous.slice("shard_inputs").merge("version" => Snapshot::VERSION, "root" => Dir.pwd,
                                                         "inputs" => @inputs, "env_hash" => @env_hash,
                                                         "source_hash" => @source_hash, "test_hashes" => @test_hashes,
                                                         "mutants" => records, "baseline" => baseline, "metrics" => metrics,
                                                         "test_load_inputs" => (@load_inputs_stable ? test_load_inputs : nil),
                                                         "worker_load_inputs" => worker_load_inputs)
        @snapshot.write(snapshot)
      end

      def self.write_merged(context, results, baseline, metrics, inputs:, worker_load_inputs: {})
        hashes = context.slice("env_hash", "test_hashes", "reuse_hash", "graph_context").transform_keys(&:to_sym)
        records = results.to_h { |result| [result.fetch("full_id"), snapshot_record(result, baseline, **hashes)] }
        data = context.slice("env_hash", "source_hash", "test_hashes")
        snapshot = Snapshot.new(scope: context.fetch("scope"))
        snapshot.write(data.merge("version" => Snapshot::VERSION, "root" => Dir.pwd, "mutants" => records, "baseline" => baseline,
                                  "metrics" => metrics, "shard_inputs" => inputs, "test_load_inputs" => {},
                                  "worker_load_inputs" => worker_load_inputs))
      end

      def self.snapshot_record(result, baseline, env_hash:, test_hashes:, reuse_hash:, graph_context:)
        files = result.fetch("covering_tests", []).map { |test| test.fetch("file") }
        record = result.merge("env_hash" => env_hash, "reuse_hash" => reuse_hash, "tests" => test_hashes.slice(*files),
                              "recorded_at" => Time.now.utc.iso8601)
        record.delete("branch_condition")
        record["observation_hash"] = observation_hash(result, baseline["probe"]) if baseline["probe"]
        graph_context && result["dependency_hashes"] ? record.merge("graph_context" => graph_context) : record
      end

      def self.observation_hash(mutant, probe)
        site = mutant.fetch("site")
        Digest::SHA256.hexdigest(JSON.generate([probe.fetch("reach").fetch(site, []).sort,
                                                probe.fetch("infect").fetch(mutant.fetch("id"), []).sort,
                                                probe.fetch("samples").fetch(site, []), probe.fetch("load_reached").include?(site)]))
      end

      # Yields a callable that returns the inputs loaded so far, for a worker that ends before the block returns.
      def self.capture_test_load_inputs(sources:, root: Dir.pwd)
        previously_loaded = $LOADED_FEATURES.dup
        installed = nil
        fingerprint = lambda do |path|
          installed ||= installed_feature_prefixes
          test_load_inputs([path], root:, sources:, installed:)
        end
        compiled = {}
        loaded = lambda do
          next {} if compiled.empty? && $LOADED_FEATURES == previously_loaded

          features = ($LOADED_FEATURES - previously_loaded) | compiled.keys
          features = features.reject { |path| made_by_run?(path, root) }
          current = test_load_inputs(features, root:, sources:, installed:)
          (current.keys | (compiled.keys & features)).to_h do |path|
            checksum = current[path]
            [path, checksum == compiled[path] ? checksum : nil]
          end
        end
        result, = capture_compiled_inputs(root:, fingerprint:, compiled:) { yield loaded }
        [result, loaded.call]
      end

      # A test that writes a temporary Ruby file and loads it is the only source of that file, and the cache tracks the test.
      def self.made_by_run?(path, root)
        prefix = TEMPORARY_PREFIXES.find { |directory| path.start_with?(directory) }
        return false unless prefix
        return false if File.join(TEMPORARY_DIRECTORY, path.delete_prefix(prefix)).start_with?("#{File.realpath(root)}/")

        File.birthtime(path) >= STARTED_AT
      rescue Errno::ENOENT
        true
      rescue NotImplementedError
        false
      end

      def self.capture_compiled_inputs(fingerprint:, root: Dir.pwd, compiled: {}, &)
        trace = TracePoint.new(:script_compiled) do |event|
          next if event.eval_script

          script = event.instruction_sequence
          next unless script.absolute_path

          path = File.expand_path(script.path, root)
          merge_load_inputs!(compiled, fingerprint.call(path))
        end
        [trace.enable(&), compiled]
      end

      def self.merge_load_inputs!(inputs, added)
        inputs.merge!(added) { |_path, before, after| before if before == after }
      end

      def self.current_load_inputs?(inputs)
        inputs.is_a?(Hash) && inputs.values.all?(String) && test_load_inputs(inputs.keys) == inputs
      end

      def self.test_load_inputs(features, root: Dir.pwd, sources: {}, installed: nil)
        prefix = "#{root}/"
        features.filter_map do |path|
          next unless path.start_with?("/") && !sources.key?(path.delete_prefix(prefix))

          installed ||= installed_feature_prefixes
          resolved = File.realpath(path)
          unless resolved.start_with?(prefix)
            next [path, nil] if path.start_with?(prefix)
            next if installed_feature?(path, resolved, installed)
          end
          checksum = Snapshot.feature_fingerprint(path, root:, resolved:) if File.file?(resolved)
          [path, checksum]
        rescue SystemCallError, IOError, ArgumentError
          [path, nil] if path.start_with?(prefix) || !path.start_with?(*installed)
        end.sort.to_h
      end

      # Tests write these files, for example in the dummy application of a Rails engine.
      def self.ignored_logs(files)
        logs = files.grep(OUTPUT_PATHS)
        logs.empty? ? logs : logs & Git.new.ignored_files("test", "spec")
      end

      def self.required_features(project_root)
        installed = installed_feature_prefixes
        $LOADED_FEATURES.filter_map do |path|
          next unless path.start_with?("/")

          relative = path.delete_prefix(project_root)
          next [relative, true] if relative != path

          resolved = File.realpath(path)
          [path, true] if resolved.start_with?(project_root) || !installed_feature?(path, resolved, installed)
        rescue SystemCallError, ArgumentError
          nil
        end.to_h
      end

      def self.installed_feature?(path, resolved, prefixes)
        path.start_with?(*prefixes) && resolved.start_with?(*prefixes)
      end

      def self.installed_feature_prefixes
        paths = RbConfig::CONFIG.values_at(*RUBY_LIBRARY_DIRS) + [File.expand_path("../..", __dir__)]
        # With BUNDLE_PATH, only Bundler itself comes from the default directory. It loads more files when it updates the lockfile.
        roots = defined?(Gem) ? [*Gem.path, Gem.default_dir] : []
        paths.concat(roots.flat_map { |root| %w[gems extensions bundler/gems].map { |part| File.join(root, part) } })
        paths.compact.uniq.flat_map do |path|
          next [] unless File.directory?(path)

          ["#{File.expand_path(path)}/", "#{File.realpath(path)}/"]
        rescue SystemCallError, ArgumentError
          []
        end.uniq
      end
      private_class_method :installed_feature?

      private

      # Whether the tests of this result still are all tests that reach the mutation. Their files are compared separately.
      def same_coverage?(record, mutant)
        return false unless valid_record?(record) && record["reuse_hash"] == @reuse_hash

        same_tests?(record, mutant)
      end

      # A path can change what the code does, so the tests must also observe the same at the mutated expression.
      def same_observations?(record, mutant, probe)
        probe && record.is_a?(Hash) && same_tests?(record, mutant) &&
          record["observation_hash"] == self.class.observation_hash(mutant, probe)
      end

      def same_tests?(record, mutant)
        return false if [record, mutant].any? { |entry| entry["load_reached"] }

        before, now = [record, mutant].map { |entry| entry["covering_tests"].to_a.map { |test| test.values_at("id", "file") }.sort }
        !now.empty? && before == now && now.all? { |_id, file| record["tests"].is_a?(Hash) && record["tests"].key?(file) }
      end

      # The inputs that make all results invalid when they change, with names for the user. An edit of a source is not one of them.
      def named_inputs(settings, dependencies, limits, boot_digest)
        names = %w[--timeout-base/--timeout-factor --jobs --verify-not-infected --verify-killed --call-graph-reuse --typecheck]
        { "the version of ripr" => VERSION, "the version of Ruby" => RUBY_DESCRIPTION, "the settings" => settings,
          "the state after the boot" => boot_digest, **names.zip(limits).to_h, **dependencies, **@test_setup_inputs }
          .transform_values { |value| digest(value)[0, 8] }
      end

      def changes_since(recorded)
        return [] unless recorded["inputs"].is_a?(Hash) && recorded["mutants"].is_a?(Hash) && !recorded["mutants"].empty?
        return [] if recorded.key?("scope") && recorded["scope"] != @scope

        loaded = recorded.values_at("test_load_inputs", "worker_load_inputs").grep(Hash).flat_map do |files|
          files.keys - (files.to_a & self.class.test_load_inputs(files.keys).to_a).map(&:first)
        end
        changed = (@inputs.keys | recorded["inputs"].keys).reject { |name| @inputs[name] == recorded["inputs"][name] }
        (changed + loaded.map { |path| path.delete_prefix("#{Dir.pwd}/") }).uniq.sort
      end

      # A new worktree starts with the results of the main one.
      def read_previous
        data = @snapshot.read
        if data.empty? && !File.exist?(Snapshot::PATH) && (directory = Git.new.main_worktree)
          data = Snapshot.new(File.join(directory, Snapshot::PATH), scope: @scope).read
        end
        data.empty? || data["root"] == Dir.pwd ? data : move(data)
      end

      # Files that Git ignores can differ between directories, so the tests run again on the original code. Only the results of
      # mutations stay, if the same tests reach them.
      def move(data)
        return {} if !data["root"].is_a?(String) || data.key?("shard_inputs")

        @moved = true
        inputs = %w[test_load_inputs worker_load_inputs].to_h do |name|
          [name, data[name]&.transform_keys { |path| path.sub(%r{\A#{Regexp.escape(data['root'])}(?=/)}) { Dir.pwd } }]
        end
        data.slice("scope", "version", "mutants", "inputs").merge(inputs)
      end

      # Files that the code can read, such as locales and templates. A change of them has an effect without a change of the code.
      def data_files(sources)
        roots = (sources.keys.filter_map { |path| path[%r{\A[^/]+(?=/)}] } | DATA_DIRECTORIES).map { |root| "#{root}/" }
        paths = begin
          Git.new.files
        rescue Error, SystemCallError
          Dir.glob(roots.map { |root| "#{root}**/*" }).grep_v(OUTPUT_PATHS)
        end
        paths.select { |path| path.start_with?(*roots) && !path.match?(NOT_DATA) } + Dir.glob(".env*")
      end

      # Files that change with each test run.
      def test_outputs(files, framework)
        logs = self.class.ignored_logs(files)
        status = ::RSpec.configuration.example_status_persistence_file_path if framework == "rspec" && defined?(::RSpec::Core)
        status ? [*logs, File.expand_path(status).delete_prefix("#{Dir.pwd}/")] : logs
      end

      # Every part of the test files that can change the tests of other files.
      def test_setup_inputs(framework)
        return @test_hashes unless !@test_hashes.empty? && TestDeclarations.unobserved?(framework)

        sources = @test_hashes.keys.to_h { |path| [path, File.binread(path)] }
        return @test_hashes unless sources.all? { |path, source| Digest::SHA256.hexdigest(source) == @test_hashes[path] }

        roots = ["test", "spec", *sources.keys.filter_map { |path| path[%r{\A[^/]+(?=/)}] }].uniq
        helpers = (roots.flat_map { |root| Dir.glob("**/*.rb", base: root).map { |path| "#{root}/#{path}" } } - sources.keys)
                  .map { |path| File.binread(path) }
        uses = (sources.values + helpers).flat_map { |source| TestDeclarations.constant_names(source) }.tally
        loads = []
        inputs = sources.each_with_object({}) do |(path, source), rest|
          contained = TestDeclarations.contained_loads(source, path:, uses:)
          contained ? loads.concat(contained) : rest[path] = Digest::SHA256.hexdigest(TestDeclarations.setup_source(source))
        end
        inputs.merge("loads" => loads.map { |feature| feature.sub(%r{\A#{Regexp.escape(Dir.pwd)}(?=/)}, ".") }.uniq.sort)
      end

      def matching_shard_inputs?(inputs)
        return false unless inputs.is_a?(Hash) && inputs["environment"] == @environment_hash

        # The other hashes cover the sources and the test files, so that an edit keeps the results that it cannot change.
        files, features = inputs.values_at("files", "features").map { |paths| paths.except(*@hashed_paths) if paths.is_a?(Hash) }
        require_relative "shard_plan"
        ShardPlan.matching_file_inputs?(files:, features:)
      rescue SystemCallError, IOError
        false
      end

      def kill_history(tests)
        baseline = @previous["baseline"]
        old_tests = baseline["tests"] if baseline.is_a?(Hash)
        old_hashes = @previous["test_hashes"]
        return {} unless old_tests.is_a?(Hash) && old_hashes.is_a?(Hash)

        history = Hash.new { |sites, site| sites[site] = [] }
        @previous.fetch("mutants", {}).each do |id, record|
          site = record["site"]
          killer = record["killed_by"]
          next unless record["status"] == "killed" && record["full_id"] == id && site.is_a?(String) && id.start_with?("#{site}::")
          next unless killer.is_a?(String) && valid_record?(record) && record["tests"].is_a?(Hash)

          old_test = old_tests[killer]
          current = tests[killer]
          next unless old_test.is_a?(Hash) && current && old_test.values_at("file", "line") == current.values_at("file", "line")

          file = current.fetch("file")
          hash = @test_hashes[file]
          history[site] << record if hash && old_hashes[file] == hash && record["tests"].fetch(file, hash) == hash
        end
        history
      end

      def reusable_graph?(record, mutant, probe)
        return false unless @graph && probe && record.is_a?(Hash) && record["graph_context"] == @graph_context
        return false unless record["status"] == "killed" || Core::Classifier::PROPAGATION.include?(record["status"]) ||
                            record["status"] == "not_detected" || Core::ReusePlanner.reported_timeout?(record)
        return false unless record["full_id"] == mutant["full_id"] && record["method_hash"] == mutant["method_hash"]
        return false if probe.fetch("load_reached").include?(mutant.fetch("site"))
        return false unless valid_record?(record) && same_tests?(record, mutant)
        return false unless record["tests"].all? { |file, hash| hash && @test_hashes[file] == hash }

        dependencies = record["dependency_hashes"]
        dependencies.is_a?(Hash) && !dependencies.empty? && @graph.signature(dependencies.keys) == dependencies &&
          record["observation_hash"] == self.class.observation_hash(mutant, probe)
      end

      def valid_record?(record)
        return false unless record.is_a?(Hash) && samples?(record["observed"]) && record["covering_tests"].is_a?(Array)
        return false unless LiteralProducts.valid_proof?(record) && valid_killers?(record)

        return false unless record["covering_tests"].all? do |test|
          test.is_a?(Hash) && test["id"].is_a?(String) && !test["id"].empty? &&
          test["file"].is_a?(String) && !test["file"].empty? && test["line"].is_a?(Integer) && test["line"].positive?
        end

        MethodExits.valid_proof?(record)
      end

      def valid_killers?(record)
        return true unless record.key?("killers")

        killers = record["killers"]
        killers.is_a?(Array) && killers.all?(String) && record["status"] == "killed" && killers.first == record["killed_by"]
      end

      def samples?(samples)
        samples.is_a?(Array) && samples.length <= 3 && samples.all? do |pair|
          pair.is_a?(Array) && pair.length == 2 && pair.all? do |value|
            value.nil? || [true, false].include?(value) || value.is_a?(String) || (value.is_a?(Numeric) && value.finite?)
          end
        end
      end

      def digest(value)
        Digest::SHA256.hexdigest(JSON.generate(value))
      end
    end
  end
end
