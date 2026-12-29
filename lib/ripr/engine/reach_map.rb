# frozen_string_literal: true

require "fcntl"
require "tempfile"
require "fileutils"
require "json"
require "rbconfig"
require_relative "../core/call_graph"
require_relative "../snapshot"
require_relative "../version"
require_relative "boot_context"
require_relative "result_cache"

module Ripr
  module Engine
    class ReachMap
      VERSION = 4
      PATH = ".ripr/reach-map.json"
      TEST_INPUTS = %w[test/**/* spec/**/* .rspec .rspec-local].freeze
      BOOT_INPUTS = %w[config/**/* db/**/* Gemfile Gemfile.lock gems.rb gems.locked .env* .ripr.yml].freeze
      SETTINGS = %i[include exclude framework tests operators arid_callees seed samples boot rails static].freeze
      PROCESS_CALLS = %i[exec fork spawn system ` popen].freeze
      PROCESS_OWNERS = [Kernel, Kernel.singleton_class, Process.singleton_class, IO.singleton_class].freeze
      FILE_WRITES = %i[write binwrite syswrite pwrite write_nonblock print printf puts putc << truncate reopen copy_stream].freeze
      FILE_METHODS = (%i[read binread readlines readline gets getc getbyte readchar readbyte readpartial read_nonblock sysread pread
                         open new foreach each each_line each_byte each_char stat lstat atime mtime ctime birthtime
                         size size? exist? exists? file? directory? symlink? readable? writable? executable? empty?
                         readlink glob [] entries children each_child] +
                      FILE_WRITES).freeze
      FILE_CALLS = FILE_METHODS.to_h { |name| [name, true] }.freeze
      CONTENT_READS = %i[read binread readlines].freeze
      FILE_OWNERS = [File, IO, File::Stat, FileTest, Dir].each_with_object({}) do |owner, owners|
        owners[owner] = owners[owner.singleton_class] = true
      end.compare_by_identity.freeze
      # File.open with a block returns the value of the block, but initialize always has the opened file.
      FILE_OPENERS = [File, IO].freeze
      # Checks only that the temporary directory of the system is usable.
      TMPDIR_PATH = Dir.method(:mktmpdir).source_location.first
      FILE_PATH = File.instance_method(:path)
      FILE_FLAGS = IO.instance_method(:fcntl)
      INSTANCE_OF = Object.instance_method(:instance_of?)
      INSTANCE_VARIABLE_GET = Object.instance_method(:instance_variable_get)
      # Rails reads templates and assets while tests run. Each reader returns the contents of the file that its variable names.
      TEMPLATE_READERS = [
        ["ActionView::Template::Sources::File", :to_s, :@filename, "actionview", "lib/action_view/template/sources/file.rb"],
        ["Propshaft::Asset", :content, :@path, "propshaft", "lib/propshaft/asset.rb"]
      ].freeze
      DIRECTORY_QUERIES = %i[[] glob].freeze
      NON_SCALAR_FILE_METHODS = (%i[open new foreach each each_line each_byte each_char each_child] + FILE_WRITES).freeze
      FILE_READS = (FILE_METHODS - NON_SCALAR_FILE_METHODS).to_h { |name| [name, true] }.freeze
      REFLECTIVE_CALLS = %i[eval class_eval module_eval instance_eval define_method define_singleton_method load
                            const_source_location].freeze
      REFLECTIVE_OWNERS = [Kernel, Kernel.singleton_class, Module, BasicObject, Binding].freeze
      INSPECTIONS = {
        RubyVM::InstructionSequence => %i[disasm disassemble to_binary to_a],
        RubyVM::InstructionSequence.singleton_class => RubyVM::InstructionSequence.singleton_methods.grep(/\A(?:of|compile_file.*)\z/),
        RubyVM::AbstractSyntaxTree.singleton_class => %i[of parse_file],
        Prism.singleton_class => Prism.singleton_methods.grep(/_file\z/)
      }.freeze
      THREAD_STARTS = %i[new start fork].freeze
      # Arrays, hashes, and strings share most names of the file methods, so those count only for the owners of files.
      EFFECT_NAMES = (REFLECTIVE_CALLS + PROCESS_CALLS + INSPECTIONS.values.flatten +
                      %i[enable disable set_trace_func add_trace_func]).to_h { |name| [name, true] }.freeze
      EFFECT_OWNERS = FILE_OWNERS.merge(Thread.singleton_class => true).compare_by_identity.freeze
      DATABASE_COPY = File.expand_path("../integration/rails_database.rb", __dir__)
      LOADER_PATH = File.expand_path("../loader.rb", __dir__)
      MAX_LOAD_INPUTS = 100_000
      MAX_LOAD_STRING_BYTES = 2 * 1024 * 1024
      MAX_LOAD_BYTES = 16 * 1024 * 1024

      attr_reader :template_inputs, :obstacle

      def self.external_fingerprints
        config_home = File.expand_path(ENV.fetch("XDG_CONFIG_HOME", "~/.config"))
        paths = [File.join(Dir.home, ".rspec"), File.join(config_home, "rspec", "options")]
        paths << Bundler.default_lockfile.to_s if defined?(Bundler) && ENV["BUNDLE_GEMFILE"]
        paths.uniq.sort.select { |path| File.file?(path) }.to_h do |path|
          [Digest::SHA256.hexdigest(File.expand_path(path)), Digest::SHA256.file(path).hexdigest]
        end
      end

      def initialize(sources, config)
        @root = Dir.pwd
        @test_patterns = TEST_INPUTS + Array(config[:tests])
        @graph = Core::CallGraph.new(sources, tests: @test_patterns)
        raise ArgumentError, "reach-map requires parseable project Ruby files" if sources.empty? || !@graph.structure_hash

        @sources = sources.to_h { |path, source| [relative_input(path), digest(source)] }
        @boot = config[:boot]
        @test_inputs = glob_fingerprints(@test_patterns)
        @boot_inputs = boot_fingerprints
        @external_inputs = self.class.external_fingerprints
        @runtime = { "ruby" => RUBY_DESCRIPTION, "platform" => RUBY_PLATFORM, "prism" => Prism::VERSION,
                     "ripr" => Ripr::VERSION, "reach_observer" => 15, "environment_hash" => Snapshot.environment_hash,
                     "loader" => ENV.fetch("RIPR_LOADER", nil) == "require" ? "require" : "load_iseq" }
        @settings = config.to_h.slice(*SETTINGS).transform_keys(&:to_s)
        @settings["boot"] = relative_input(@boot) if @boot
        @reach = Hash.new { |hash, id| hash[id] = {} }
        @unattributed = {}
        @opaque_tests = {}
        @thread_tests = {}.compare_by_identity
        @template_inputs = {}
        @compiled_ruby_inputs = {}
        @opaque_load = false
        @load_reads = Digest::SHA256.new
        @block_globs = []
        @load_read_count = 0
        @load_bytes = 0
        @unresolved_files = $LOADED_FEATURES.filter_map { |path| @graph.source_path(path) }.to_h { |path| [path, true] }
      end

      def capture(loading: true, methods: true, &)
        @test_thread = Thread.current unless loading
        directory_returns = start_directory_return_traces(loading)
        template_traces = start_template_traces unless loading
        if !loading && @settings["rails"]
          require_relative "storage_upload_reads"
          @storage_upload_reads = StorageUploadReads.start(@root, @sources) { record_opaque }
        end
        traces = effect_traces(loading, methods:, returns: !directory_returns)
        if methods
          result, compiled = capture_ruby_inputs do
            enable_traces(traces, (Thread.current if loading), &)
          end
          ResultCache.merge_load_inputs!(@compiled_ruby_inputs, compiled)
          result
        else
          capture_tracepoint_calls(traces, loading, &)
        end
      ensure
        @storage_upload_reads&.close
        @storage_upload_reads = nil
        directory_returns&.reverse_each(&:disable)
        if template_traces
          template_traces.each(&:disable)
          @opaque_load = true unless @template_readers.empty?
          @template_readers = nil
        end
      end

      def observations
        { "reach" => @reach.sort.to_h.transform_values { |ids| ids.keys.sort }, "unattributed" => @unattributed.keys.sort,
          "unresolved_files" => @unresolved_files.keys.sort, "opaque_tests" => @opaque_tests.keys.sort,
          "opaque_load" => @opaque_load || untracked_external_feature?, "load_reads" => @load_reads.hexdigest }
      end

      def matching_load?(digest)
        !@opaque_load && digest == @load_reads.hexdigest
      end

      def provenance
        { "runtime" => @runtime, "settings" => @settings, "structure_hash" => @graph.structure_hash,
          "method_hashes" => @graph.method_hashes, "sources" => @sources, "deferred_methods" => @graph.deferred_methods,
          "boot_inputs" => @boot_inputs, "external_inputs" => @external_inputs }
      end

      def method_ids(mutant)
        name = mutant.subject.split(/[.#]/, 2).last.sub(/\[\d+\]\z/, "")
        @graph.methods_at(mutant.location.file, mutant.method_start, name)
      end

      def test_inputs(paths)
        @test_inputs.merge(fingerprints(paths)).sort.to_h
      end

      def required_inputs
        prefix = "#{@root}/"
        features = $LOADED_FEATURES | @compiled_ruby_inputs.keys
        paths = features.filter_map { |path| path.delete_prefix(prefix) if path.start_with?(prefix) }
        templates = @template_inputs.filter_map do |path, checksum|
          [path.delete_prefix(prefix), template_fingerprint(path, checksum)] if path.start_with?(prefix)
        end.to_h
        fingerprints(paths - @sources.keys - @test_inputs.keys - @boot_inputs.keys, track_resolution: true).merge(templates)
      end

      def gem_templates
        @template_inputs.filter_map do |path, checksum|
          key = gem_template_key(path) unless path.start_with?("#{@root}/")
          [key, template_fingerprint(path, checksum)] if key
        end.sort.to_h
      end

      def matching_gem_templates?(inputs)
        inputs.is_a?(Hash) && inputs.all? do |key, checksum|
          name, relative = key.split(":", 2)
          spec = Gem.loaded_specs[name] if defined?(Gem)
          next false unless spec && relative

          path = "#{File.expand_path(spec.full_gem_path)}/#{relative}"
          File.expand_path(path) == path && File.file?(path) && File.realpath(path) == path && template_fingerprint(path) == checksum
        end
      rescue IOError, SystemCallError, ArgumentError
        false
      end

      def untracked_external_feature?
        prefix = "#{@root}/"
        $LOADED_FEATURES.any? do |path|
          next false unless path.start_with?("/") && !path.start_with?(prefix)
          next false if ResultCache.made_by_run?(path, @root)

          File.realpath(path).start_with?(prefix)
        rescue SystemCallError, ArgumentError
          true
        end
      end

      def external_required_inputs
        libraries = RbConfig::CONFIG.values_at(*%w[rubylibdir rubyarchdir sitelibdir sitearchdir vendorlibdir vendorarchdir])
        libraries << File.expand_path("../..", __dir__)
        if defined?(Gem)
          libraries.concat(Gem.path.flat_map { |root| %w[gems extensions bundler/gems].map { |part| File.join(root, part) } })
        end
        installed = libraries.compact.uniq.select { |path| File.directory?(path) }.flat_map do |path|
          ["#{File.expand_path(path)}/", "#{File.realpath(path)}/"]
        end

        prefix = "#{@root}/"
        $LOADED_FEATURES.filter_map do |path|
          next unless path.start_with?("/") && !path.start_with?(prefix)
          next if ResultCache.made_by_run?(path, @root)

          resolved = File.realpath(path)
          return nil if resolved.start_with?(prefix)
          next if path.start_with?(*installed) && resolved.start_with?(*installed)

          return nil unless File.file?(resolved)

          [digest(path), Snapshot.feature_fingerprint(path, root: @root, resolved:)]
        end.sort.to_h
      rescue SystemCallError, IOError, ArgumentError
        nil
      end

      def matching_required_inputs?(inputs, observed: {})
        return false unless inputs.is_a?(Hash) && observed <= inputs

        remaining = inputs.except(*observed.keys)
        fingerprints(remaining.keys, track_resolution: true) == remaining
      end

      def recorded_inputs
        required = required_inputs
        external = external_required_inputs
        { "required_inputs" => required, "gem_templates" => gem_templates, "external_features" => external,
          "ruby_inputs_match" => matching_ruby_inputs?(@compiled_ruby_inputs, required:, external:) }
      end

      def capture_ruby_inputs(&)
        ResultCache.capture_compiled_inputs(root: @root, fingerprint: method(:ruby_input), &)
      end

      def matching_ruby_inputs?(inputs, required: {}, external: {})
        prefix = "#{@root}/"
        outside = external.is_a?(Hash) ? external : {}
        inputs.all? do |path, checksum|
          next true if ResultCache.made_by_run?(path, @root)
          next false unless checksum

          fingerprint = path.start_with?(prefix) ? required[path.delete_prefix(prefix)] : outside[digest(path)]
          checksum == (fingerprint || ruby_input(path)[path])
        end
      end

      def test_metadata(test)
        { "file" => relative_input(test.fetch("file")), "line" => test.fetch("line") }
      end

      def database_inputs(rails)
        rails ? rails.cache_snapshot_paths&.map { |path| Digest::SHA256.file(path).hexdigest } : []
      rescue SystemCallError, IOError
        nil
      end

      def stable_inputs?
        Dir.pwd == @root && @sources == fingerprints(@sources.keys) && glob_fingerprints(@test_patterns) == @test_inputs &&
          boot_fingerprints == @boot_inputs && self.class.external_fingerprints == @external_inputs
      end

      def write(result, discovered, test_files, framework, base, git, database_inputs:)
        raise ArgumentError, "working directory changed during reach-map capture" unless Dir.pwd == @root

        tests = result.fetch("tests").transform_values { |test| test_metadata(test) }
        expected = discovered.to_h { |test| [test.fetch("id"), test_metadata(test)] }
        unless !tests.empty? && tests == expected && complete_attribution?(result.fetch("observations"), tests)
          raise BaselineFailure, "reach-map requires a complete baseline"
        end

        raise ArgumentError, "Git HEAD changed during reach-map capture" unless git.clean_head == base

        required = result.fetch("required_inputs")
        templates = result.fetch("gem_templates")
        unless stable_inputs? && matching_required_inputs?(required) && matching_gem_templates?(templates)
          raise ArgumentError, "project inputs changed during reach-map capture"
        end
        raise BaselineFailure, "Ruby dependencies changed during reach-map capture" unless result.fetch("ruby_inputs_match")

        inputs = test_inputs(test_files + tests.values.map { |test| test.fetch("file") })
        manifest = provenance.merge("version" => VERSION, "base" => base, "project_prefix" => git.project_prefix,
                                    "framework" => framework, "database_inputs" => database_inputs, "tests" => tests,
                                    "test_order" => tests.keys, "test_files" => inputs, "test_load_order" => test_files,
                                    "required_inputs" => required, "gem_templates" => templates,
                                    "external_features" => result.fetch("external_features"))
        atomic_write(manifest.merge(result.fetch("observations")))
        PATH
      end

      private

      def ruby_input(path)
        { path => Snapshot.feature_fingerprint(path, root: @root) }
      rescue SystemCallError, IOError, ArgumentError
        { path => nil }
      end

      def record(event)
        path = @graph.source_path(event.path)
        return unless path

        ids = @graph.methods_at(path, event.lineno, event.method_id)
        if ids.empty?
          @unresolved_files[path] = true
        elsif (test = R.current_test)
          ids.each { |id| @reach[id][test] = true }
        else
          ids.each { |id| @unattributed[id] = true }
        end
      end

      def complete_attribution?(observations, tests)
        observations.fetch("reach").values.all? { |ids| ids.all? { |id| tests.key?(id) } } &&
          observations.fetch("opaque_tests").all? { |id| tests.key?(id) }
      end

      def record_opaque(event = nil)
        test = running_test
        return record_opaque_load(event) unless test

        @opaque_tests[test] = true
        # A thread can outlive the test that started it and affect the test that runs now.
        current = @test_thread&.thread_variable_get(:ripr_current_test)
        @opaque_tests[current] = true if current
      end

      def record_opaque_load(event)
        @opaque_load = true
        @obstacle ||= BootContext.describe(event, @root) if event
      end

      # A thread belongs to the test that started it. It can run before Thread.new returns it to that test.
      def running_test
        R.current_test || @thread_tests[Thread.current] || (@starting_test unless Thread.current.equal?(@test_thread))
      end

      def observe_thread(event)
        if event.event == :c_call
          @starting_test = running_test
        elsif event.event == :c_return
          @thread_tests[event.return_value] = @starting_test if @starting_test
          @starting_test = nil
        end
      end

      def start_directory_return_traces(loading)
        queries = DIRECTORY_QUERIES.map { |name| Dir.method(name) }
        return unless queries.all? { |query| query.source_location&.first == "<internal:dir>" }

        owner_thread = Thread.current
        traces = []
        queries.each do |query|
          trace = TracePoint.new(*(loading && query.name == :glob ? %i[call return] : %i[return])) do |event|
            next unless Thread.current.equal?(owner_thread)
            next list_block_glob(event) if event.event == :call

            @block_glob = (@block_globs.pop if event.method_id == :glob && event.return_value.nil?)
            observe_effect(event, loading)
          end
          traces << trace
          trace.enable(target: query)
        end
        traces
      rescue ArgumentError, NameError
        traces&.reverse_each(&:disable)
        nil
      end

      # A test run makes tens of millions of calls, and almost none of them is an effect. Each trace drops the others
      # without calling a method.
      def effect_traces(loading, methods:, returns:)
        traces = [
          TracePoint.new(:c_return) do |event|
            owner = event.defined_class
            observe_effect(event, loading) if EFFECT_OWNERS[owner] || (defined?(::Pathname) && ::Pathname.equal?(owner))
          end,
          TracePoint.new(:c_call) do |event|
            owner = event.defined_class
            observe_effect(event, loading) if EFFECT_OWNERS[owner] || EFFECT_NAMES[event.method_id] ||
                                              (defined?(::Pathname) && ::Pathname.equal?(owner))
          end
        ]
        traces << TracePoint.new(:return) { |event| observe_effect(event, loading) if EFFECT_OWNERS[event.defined_class] } if returns
        return traces unless methods

        # This trace also sees when a tracer starts, so it starts last.
        traces << TracePoint.new(:call) do |event|
          owner = event.defined_class
          observe_effect(event, loading) if EFFECT_OWNERS[owner] || EFFECT_NAMES[event.method_id] ||
                                            (defined?(::Pathname) && ::Pathname.equal?(owner))
          record(event) if @graph.source_path(event.path)
        end
      end

      def enable_traces(traces, thread, &block)
        trace, *rest = traces
        return trace.enable(target_thread: thread, &block) if rest.empty?

        trace.enable(target_thread: thread) { enable_traces(rest, thread, &block) }
      end

      def capture_tracepoint_calls(effect_traces, loading)
        observing = false
        traces = []
        %i[enable disable].each do |name|
          target = TracePoint.instance_method(name)
          next unless target.source_location&.first == "<internal:trace_point>"

          trace = TracePoint.new(:call) { |event| observe_effect(event, loading) if observing }
          traces << trace
          trace.enable(target:)
        end
        enable_traces(effect_traces, (Thread.current if loading)) do
          observing = true
          yield
        ensure
          observing = false
        end
      ensure
        traces&.reverse_each(&:disable)
      end

      def start_template_traces
        return unless @settings["rails"] && defined?(Gem)

        readers = TEMPLATE_READERS.filter_map do |type, name, variable, gem, file|
          next unless Object.const_defined?(type) && (spec = Gem.loaded_specs[gem])

          path = File.join(spec.full_gem_path, file)
          reader = Object.const_get(type).instance_method(name)
          [reader, variable, path] if reader.source_location&.first == path
        end
        return if readers.empty?

        @template_reader_paths = readers.map(&:last)
        @template_readers = Hash.new(0)
        @template_gem_roots = Gem.loaded_specs.map { |name, spec| [name, "#{File.expand_path(spec.full_gem_path)}/"] }
                                 .sort_by { |_, root| -root.bytesize }
        traces = []
        readers.each do |reader, variable, _path|
          trace = trace_template(reader, variable)
          traces << trace
        end
        traces
      rescue ArgumentError
        traces&.each(&:disable)
        @template_readers = nil
        nil
      end

      def trace_template(reader, variable)
        trace = TracePoint.new(:call, :return) do |event|
          thread = Thread.current
          if event.event == :call
            @template_readers[thread] += 1
          else
            @template_readers[thread] -= 1
            @template_readers.delete(thread) if @template_readers[thread].zero?
            record_template(INSTANCE_VARIABLE_GET.bind_call(event.self, variable), event.return_value)
          end
        end
        trace.enable(target: reader)
        trace
      end

      def record_template(path, contents)
        path = path.to_s if defined?(::Pathname) && INSTANCE_OF.bind_call(path, ::Pathname)
        return record_opaque unless INSTANCE_OF.bind_call(path, String) && INSTANCE_OF.bind_call(contents, String)

        absolute = File.expand_path(path)
        resolved = File.realpath(absolute)
        return record_opaque unless absolute == resolved
        return record_opaque unless absolute.start_with?("#{@root}/") || gem_template_key(absolute)

        checksum = digest(contents)
        record_opaque unless (@template_inputs[absolute] ||= checksum) == checksum
      rescue IOError, SystemCallError, ArgumentError
        record_opaque
      end

      def gem_template_key(path)
        name, root = @template_gem_roots.find { |_name, prefix| path.start_with?(prefix) }
        "#{name}:#{path.delete_prefix(root)}" if name
      end

      def template_fingerprint(path, content_digest = nil)
        Snapshot.feature_fingerprint(path, root: @root, resolved: path, content_digest:)
      end

      def observe_effect(event, loading)
        name = event.method_id
        # The targeted Rails trace verifies the actual contents returned by this read.
        if %i[read binread].include?(name) && @template_readers&.key?(Thread.current) && event.self.equal?(File) &&
           @template_reader_paths.include?(event.path)
          return
        end

        return observe_thread(event) if !loading && event.defined_class == Thread.singleton_class && THREAD_STARTS.include?(name)

        if (FILE_CALLS[name] && file_owner?(event.defined_class)) || (name == :initialize && FILE_OPENERS.include?(event.defined_class))
          return if event.path == TMPDIR_PATH

          indirect_read = CONTENT_READS.include?(name)
          # Ruby 4.0 defines Pathname in Ruby. The File and Dir calls below it are observed.
          return if event.event == :call && event.path.start_with?("<internal:pathname")
          return if event.path == LOADER_PATH || !project_invocation?(event.path, indirect_read:)

          if %i[call return].include?(event.event) && builtin_directory_query?(event)
            if event.event == :return
              loading ? record_load_read(event) : record_opaque(event)
            end
          elsif event.event != :return
            observe_file(event, loading)
          end
        elsif %i[call c_call].include?(event.event) && opaque_call?(event, loading:)
          record_opaque(event)
        end
      end

      def builtin_directory_query?(event)
        event.defined_class == Dir.singleton_class && DIRECTORY_QUERIES.include?(event.method_id) && event.path == "<internal:dir>"
      end

      def observe_file(event, loading)
        return if @storage_upload_reads&.checksum_read?(event)

        name = event.method_id
        returning = event.event == :c_return
        if loading && FILE_READS[name] && event.event != :call
          record_load_read(event) if returning
        elsif name == :initialize
          record_opaque(event) if returning && !unchanged_fixture?(event.self, opened: true)
        elsif %i[new open].include?(name) && FILE_OPENERS.any? { |owner| event.defined_class == owner.singleton_class }
          nil
        elsif !returning && (FILE_WRITES.include?(name) || !unchanged_fixture?(event.self))
          record_opaque(event)
        end
      end

      def record_load_read(event)
        value = event.return_value
        value = @block_glob if event.event == :return && event.method_id == :glob && value.nil?
        @load_read_count += 1
        if @load_read_count > MAX_LOAD_INPUTS || !scalar_file_value?(value) || (event.method_id == :glob && !value.is_a?(Array))
          record_opaque_load(event)
          return
        end

        input = Marshal.dump([event.path.delete_prefix("#{@root}/"), event.method_id, value])
        @load_bytes += input.bytesize
        if @load_bytes > MAX_LOAD_BYTES
          record_opaque_load(event)
        else
          @load_reads << input
        end
      end

      # With a block, Dir.glob returns nil, so the same arguments list the files before the block can change them.
      def list_block_glob(event)
        return unless event.binding.eval("block_given?", __FILE__, __LINE__)

        pattern, flags, base, sort = %i[pattern flags base sort].map { |name| event.binding.local_variable_get(name) }
        @block_globs << Dir.glob(pattern, flags, base:, sort:)
      rescue StandardError
        @block_globs << nil
      end

      def scalar_file_value?(value)
        case value
        when NilClass, TrueClass, FalseClass, Integer then true
        when String then value.bytesize <= MAX_LOAD_STRING_BYTES
        when Array then value.size <= 1_024 && value.all? { |entry| entry.is_a?(String) && entry.bytesize <= 4_096 }
        else false
        end
      end

      def unchanged_fixture?(value, opened: false)
        return false unless INSTANCE_OF.bind_call(value, File)

        absolute = FILE_PATH.bind_call(value)
        return false unless absolute.is_a?(String)
        return false unless absolute.start_with?("#{@root}/test/fixtures/", "#{@root}/spec/fixtures/")
        return false unless absolute == File.realpath(absolute)

        path = absolute.delete_prefix("#{@root}/")
        return false unless @test_inputs.key?(path) && !@sources.key?(path)

        !opened || (FILE_FLAGS.bind_call(value, Fcntl::F_GETFL) & Fcntl::O_ACCMODE) == Fcntl::O_RDONLY
      rescue IOError, TypeError, SystemCallError
        false
      end

      def opaque_call?(event, loading:)
        name = event.method_id
        owner = event.defined_class
        return !database_copy? if PROCESS_CALLS.include?(name) && PROCESS_OWNERS.include?(owner)
        return true if name == :load && REFLECTIVE_OWNERS.include?(owner) && !loading
        return !BootContext::FORWARDABLE.include?(event.path) && project_invocation?(event.path) if INSPECTIONS[owner]&.include?(name)
        return project_invocation?(event.path) if owner == TracePoint && %i[enable disable].include?(name)

        relevant = %i[set_trace_func add_trace_func].include?(name) ||
                   (REFLECTIVE_CALLS.include?(name) && REFLECTIVE_OWNERS.include?(owner))
        relevant && project_path?(event.path)
      end

      # ripr copies the test databases with the commands of the server. Their contents are compared separately.
      def database_copy?
        caller_locations(2, 14).any? { |frame| frame.absolute_path == DATABASE_COPY }
      end

      def file_owner?(owner)
        FILE_OWNERS[owner] || (defined?(::Pathname) && owner == ::Pathname)
      end

      def project_invocation?(path, indirect_read: false)
        return true if project_path?(path)

        first_caller = true
        depth = -1
        Thread.each_caller_location do |frame|
          depth += 1
          next if depth.zero? # Skip the observer frame, as with caller_locations(2).
          break if depth > 12 && !indirect_read

          location = frame.absolute_path || frame.path
          next if location == __FILE__ || location == path || frame.path == path || location.start_with?("<internal:")

          # Deeper eval labels can belong to the CLI launcher.
          candidate = first_caller ? location : frame.absolute_path
          return true if project_path?(candidate)

          # Loading Ruby libraries has its own dependency checks.
          return false if !indirect_read || %w[require require_relative].include?(frame.base_label)

          first_caller = false
        end
        false
      end

      def project_path?(path)
        path && !path.start_with?("<", "(") && File.expand_path(path, @root).start_with?("#{@root}/")
      end

      def relative_input(path, resolved: nil)
        absolute = File.expand_path(path, @root)
        unless absolute.start_with?("#{@root}/") && (resolved || File.realpath(absolute)).start_with?("#{@root}/")
          raise ArgumentError, "reach-map requires project inputs inside the Git worktree: #{path}"
        end

        absolute.delete_prefix("#{@root}/")
      end

      def fingerprints(paths, track_resolution: false)
        absolute_paths = paths.map { |path| File.expand_path(path, @root) }
        absolute_paths.uniq.sort.select { |path| File.file?(path) }.to_h do |path|
          resolved = File.realpath(path)
          relative = relative_input(path, resolved:)
          checksum = if track_resolution
                       Snapshot.feature_fingerprint(path, root: @root, resolved:)
                     else
                       Digest::SHA256.file(resolved).hexdigest
                     end
          [relative, checksum]
        end
      end

      def glob_fingerprints(patterns)
        fingerprints(Dir.glob(patterns, File::FNM_DOTMATCH, base: @root))
      end

      def boot_fingerprints
        inputs = glob_fingerprints(BOOT_INPUTS)
        @boot ? inputs.merge(fingerprints([@boot])) : inputs
      end

      def digest(content)
        Digest::SHA256.hexdigest(content)
      end

      def atomic_write(data)
        path = File.join(@root, PATH)
        directory = File.dirname(path)
        raise ArgumentError, "reach-map requires .ripr inside the Git worktree" if File.symlink?(directory)

        FileUtils.mkdir_p(directory)
        Tempfile.create(["reach-map-", ".json"], directory) do |file|
          file.write(JSON.generate(data))
          file.flush
          file.fsync
          file.close
          File.rename(file.path, path)
        end
      end
    end
  end
end
