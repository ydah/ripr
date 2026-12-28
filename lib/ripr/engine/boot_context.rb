# frozen_string_literal: true

require "digest/sha2"
require "prism"
require "rbconfig"
require "securerandom"
require_relative "../snapshot"

module Ripr
  module Engine
    class BootContext
      PROJECT_INPUTS = %w[{config,db,app,lib,test,spec}/**/* Gemfile Gemfile.lock gems.rb gems.locked .env* .ripr.yml].freeze
      READS = %i[read binread readlines readline gets getc getbyte readchar readbyte readpartial read_nonblock sysread pread].freeze
      FILE_QUERIES = %i[exist? exists? file? directory? symlink? readable? writable? executable? size size? empty? realpath readlink].freeze
      DIRECTORY_QUERIES = %i[glob [] entries children pwd getwd].freeze
      FILESYSTEM = [File, IO, Dir, FileTest, File::Stat].flat_map { |type| [type, type.singleton_class] }
                                                        .to_h { |type| [type, true] }.compare_by_identity.freeze
      FILE_HANDLES = %i[absolute_path absolute_path? expand_path dirname basename split join extname fnmatch fnmatch? path open close
                        closed? binmode set_encoding external_encoding internal_encoding].freeze
      SAFE_FILESYSTEM = (READS + FILE_QUERIES + DIRECTORY_QUERIES + FILE_HANDLES).freeze
      PROCESSES = %i[system exec fork spawn ` popen].freeze
      PROCESS_OWNERS = [Kernel, Kernel.singleton_class, Process.singleton_class, IO.singleton_class].freeze
      KERNEL_RANDOM_OWNERS = [Kernel, Kernel.singleton_class].freeze
      ARRAY_RANDOM = %i[sample shuffle shuffle!].freeze
      # The process ID is not one of these: applications store it to notice a fork, and ripr forks for each mutation anyway.
      RUNTIME_EFFECTS = (%i[now current today new at clock_gettime random_number rand srand
                            uuid hex bytes urandom] + ARRAY_RANDOM).freeze
      NETWORK = %i[new open start connect connect_nonblock bind listen accept accept_nonblock tcp udp getaddrinfo
                   gethostbyname send recv].freeze
      ISEQ = RubyVM::InstructionSequence
      INSTRUCTION_READS = %i[disasm disassemble to_binary to_a].freeze
      # A boot makes hundreds of thousands of calls. Only these and the calls to FILESYSTEM can make it opaque.
      WATCHED = (PROCESSES + NETWORK + RUNTIME_EFFECTS + INSTRUCTION_READS + Prism.singleton_methods.grep(/_file\z/) +
                 %i[open of parse_file set_trace_func add_trace_func enable disable]).to_h { |call| [call, true] }.freeze
      # The standard library generates a method for each delegator. It inspects and evaluates only its own scripts.
      FORWARDABLE = %w[forwardable.rb forwardable/impl.rb].map { |path| File.join(RbConfig::CONFIG["rubylibdir"], path) }.freeze
      # Ruby loads its encodings when a string first needs them, such as when Bootsnap has no cache and parses the files.
      ENCODINGS = File.join(RbConfig::CONFIG["rubyarchdir"], "enc/")
      DATABASE_COPY = File.expand_path("../integration/rails_database.rb", __dir__)
      OWN_FILES = "#{File.expand_path('..', __dir__)}/".freeze
      CLASS_OF = Object.instance_method(:class)
      IS_A = Object.instance_method(:is_a?)
      MODULE_SUBCLASS = Module.instance_method(:<=)
      SAME = BasicObject.instance_method(:equal?)
      FILE_PATH = File.instance_method(:path)
      SCALARS = [NilClass, TrueClass, FalseClass, Integer].freeze
      RUNTIME_DIRS = %w[rubylibdir rubyarchdir sitelibdir sitearchdir vendorlibdir vendorarchdir].freeze

      # The operation that prevents the reuse of results.
      attr_reader :obstacle

      # Names the operation of an event and the nearest line of the project that led to it.
      def self.describe(event, root)
        operation = if event.method_id == :initialize then "#{event.defined_class}.open"
                    elsif event.event != :script_compiled
                      receiver = event.self
                      IS_A.bind_call(receiver, Module) ? "#{receiver}.#{event.method_id}" : "#{event.defined_class}##{event.method_id}"
                    elsif event.eval_script
                      "eval"
                    else
                      "loading #{event.instruction_sequence.path}"
                    end
        frames = caller_locations.filter_map do |frame|
          path = frame.absolute_path || frame.path
          [File.expand_path(path, root), frame.lineno] unless path.start_with?("<", "(", OWN_FILES)
        end
        gem, line = frames.first
        operation += " in #{gem[%r{.*/gems/(.+)}, 1]}:#{line}" if gem&.include?("/gems/") && !gem.start_with?("#{root}/")
        file, line = frames.find { |path, _line| path.start_with?("#{root}/") }
        file ? "#{operation} at #{file.delete_prefix("#{root}/")}:#{line}" : operation
      end

      def initialize(boot:, rails:, source_paths: [], root: Dir.pwd)
        @root = File.realpath(root)
        @boot = File.expand_path(boot || "config/environment.rb", @root)
        @rails = rails
        @sources = source_paths.filter_map { |path| real_file(path) }.to_h { |path| [path, true] }
        @used_sources = {}
        @scripts = {}
        @inputs = Digest::SHA256.new
        @evaluated = []
        @project_paths = {}
        @source_files = {}
        @runtime_prefixes = (RbConfig::CONFIG.values_at(*RUNTIME_DIRS) + [File.expand_path("../..", __dir__)]).filter_map do |path|
          "#{File.realpath(path)}/" if path && File.directory?(path)
        end
        @initial_features = $LOADED_FEATURES.dup
        @before_environment = Snapshot.environment_hash
        @observed = false
        @opaque = !project_path?(@boot)
        @obstacle = "the boot file is outside the project" if @opaque
      end

      def observe(&)
        @observed = true
        return yield if @opaque

        traces = []
        inspect_boot = lambda do |event|
          inspect_event(event) unless @opaque
          traces.reverse_each(&:disable) if @opaque
        end
        %i[glob []].each do |call|
          target = Dir.method(call)
          next unless target.source_location&.first == "<internal:dir>"

          query_trace = TracePoint.new(:return, &inspect_boot)
          traces << query_trace
          query_trace.enable(target:)
        end
        # Almost all events of a boot are irrelevant, so each trace drops them with one or two lookups.
        traces << TracePoint.new(:c_return) do |event|
          next unless FILESYSTEM.key?(event.defined_class) || event.defined_class.equal?(ISEQ.singleton_class)

          inspect_event(event) unless @opaque
          traces.reverse_each(&:disable) if @opaque
        end
        traces << TracePoint.new(:c_call) do |event|
          next unless WATCHED.key?(event.method_id) || FILESYSTEM.key?(event.defined_class)

          inspect_event(event) unless @opaque
          traces.reverse_each(&:disable) if @opaque
        end
        traces << TracePoint.new(:script_compiled, &inspect_boot)
        traces.last(3).each { |trace| trace.enable(target_thread: Thread.current) }
        # This trace also sees when a tracer starts, so it starts last.
        calls = TracePoint.new(:call, :b_call) do |event|
          next unless WATCHED.key?(event.method_id) || source_file(event.path) || FILESYSTEM.key?(event.defined_class)

          inspect_event(event) unless @opaque
          traces.reverse_each(&:disable) if @opaque
        end
        traces << calls
        calls.enable(&)
      ensure
        traces&.reverse_each(&:disable)
      end

      # The result cache compares the part of the test files that has an effect on other tests.
      def fingerprint(sqlite_snapshots: nil, test_paths: [])
        return unless @observed && !@opaque

        @obstacle = ("ripr cannot compare the contents of the test database" if @rails && !sqlite_snapshots)
        return if @obstacle

        boot = real_file(@boot)
        return unless project_path?(boot) && @scripts.keys.all? { |path| File.file?(path) }

        features = ($LOADED_FEATURES - @initial_features).filter_map { |path| real_file(path) unless path.start_with?(ENCODINGS) }
        return unless features.all? { |path| known_script?(path) }

        tests = test_paths.to_h { |path| [real_file(path), true] }
        files = input_files(boot, features).each_with_object([]) do |path, inputs|
          from_boot = @scripts[path]
          if @sources[path] && !@used_sources[path] && path != boot
            inputs << [path, nil]
          else
            current = digest_file(path)
            break if from_boot && from_boot != current

            inputs << [path, current] unless tests[path]
          end
        end
        return unless files

        database = sqlite_snapshots&.map { |path| digest_file(path) }
        # Gems can evaluate the same script again for each test class or group.
        digest([@root, @rails, boot, files, @inputs.hexdigest, @evaluated.uniq.sort, @before_environment,
                Snapshot.environment_hash, database, $LOAD_PATH.map(&:dup)])
      rescue SystemCallError, IOError, TypeError
        nil
      end

      private

      def inspect_event(event)
        case event.event
        when :script_compiled
          observe_script(event)
        when :c_return
          if event.defined_class.equal?(ISEQ.singleton_class) then observe_instructions(event)
          else observe_input(event)
          end
        when :return
          observe_query(event) if project_invocation?(event.path)
        else
          observe_source(event) unless event.event == :c_call
          @opaque = opaque_event?(event) && !test_database?
        end
      rescue SystemCallError, IOError, TypeError
        @opaque = true
      ensure
        @obstacle ||= self.class.describe(event, @root) if @opaque
      end

      def observe_script(event)
        if (script = event.eval_script)
          # Gems define methods with class_eval and module_eval. The digest of the script is enough for these.
          # Their order, and the order of the methods in one script, follows the method table of a class, which can differ
          # between processes.
          @opaque = project_path?(event.path) || (%i[eval instance_eval].include?(event.method_id) &&
                                                  !FORWARDABLE.include?(event.path) && event.path != erb_path &&
                                                  !!project_invocation?(event.path))
          @evaluated << digest(script.b.split(/;?(?=\bdef )/n).sort)
        else
          iseq = event.instruction_sequence
          path = real_file(iseq.absolute_path || iseq.path)
          return unless path

          @opaque = !known_script?(path)
          @scripts[path] = digest_file(path) unless @opaque || @sources[path]
        end
      end

      def observe_source(event)
        file = source_file(event.path)
        @used_sources[file] = true if file
      end

      def source_file(path)
        return unless path

        @source_files.fetch(path) do
          file = real_file(path) if @sources[path] || project_path?(path)
          @source_files[path] = (file if @sources[file])
        end
      end

      # A gem can look up its own methods. Their code is the same in each run, unlike the instrumented code of the project.
      def observe_instructions(event)
        return unless event.method_id == :of

        @opaque = project_path?(event.path) || project_path?(event.return_value&.path)
      end

      def observe_input(event)
        return unless FILESYSTEM.key?(event.defined_class)

        call = event.method_id
        receiver = event.self
        if READS.include?(call) && (SAME.bind_call(receiver, File) || SAME.bind_call(receiver, IO) || IS_A.bind_call(receiver, IO))
          return if call == :readpartial && IS_A.bind_call(receiver, File) && bootsnap_index?(receiver)

          @opaque = true if IS_A.bind_call(receiver, IO) && !IS_A.bind_call(receiver, File)
          record_input(call, event.return_value) unless @opaque
        elsif (FILE_QUERIES.include?(call) || DIRECTORY_QUERIES.include?(call)) && project_invocation?(event.path)
          observe_query(event)
        end
      end

      def observe_query(event)
        call = event.method_id
        value = event.return_value
        @opaque = true if value.nil? && %i[glob [] entries children].include?(call)
        record_input(call, value) unless @opaque
      end

      def record_input(call, value)
        shape = if CLASS_OF.bind_call(value) == Array
                  value.map { |item| input_value(item) } unless value.size > 16_384
                else
                  [input_value(value)]
                end
        @opaque = !shape || shape.include?(nil)
        @inputs << digest([call, shape]) unless @opaque
      end

      def input_value(value)
        type = CLASS_OF.bind_call(value)
        return [value] if SCALARS.include?(type)
        return unless type == String

        [value.encoding.name, Digest::SHA256.hexdigest(value)]
      end

      def opaque_event?(event)
        call = event.method_id
        owner = event.defined_class
        return false unless WATCHED.key?(call) || FILESYSTEM.key?(owner)

        receiver = event.self
        return true if PROCESSES.include?(call) && PROCESS_OWNERS.include?(owner)
        return true if defined?(::Socket) && NETWORK.include?(call) && socket?(receiver)
        return true if source_inspection?(event, owner, call)
        if (FILESYSTEM.key?(owner) && !SAFE_FILESYSTEM.include?(call)) || (owner == Kernel && call == :open)
          return !!project_invocation?(event.path)
        end
        return false unless RUNTIME_EFFECTS.include?(call) && project_invocation?(event.path) && !simplecov?(event.path)

        [Time, Process, Random, ::SecureRandom].any? { |type| SAME.bind_call(type, receiver) } ||
          (call != :current && SAME.bind_call(Thread, receiver)) ||
          (defined?(::Date) && SAME.bind_call(::Date, receiver)) || (defined?(::DateTime) && SAME.bind_call(::DateTime, receiver)) ||
          (KERNEL_RANDOM_OWNERS.include?(owner) && %i[rand srand].include?(call)) ||
          (owner == Array && ARRAY_RANDOM.include?(call))
      end

      def source_inspection?(event, owner, call)
        return true if %i[set_trace_func add_trace_func].include?(call)
        return !debugger? if owner == TracePoint && %i[enable disable].include?(call)
        return true if owner == RubyVM::AbstractSyntaxTree.singleton_class && %i[of parse_file].include?(call)
        return true if defined?(Prism) && owner == Prism.singleton_class && call.to_s.end_with?("_file")
        return false unless owner == ISEQ && INSTRUCTION_READS.include?(call) && !FORWARDABLE.include?(event.path)

        bootsnap = Gem.loaded_specs["bootsnap"] if defined?(Gem)
        call != :to_binary || !bootsnap || event.path != File.join(bootsnap.full_gem_path, "lib/bootsnap/compile_cache/iseq.rb")
      end

      def socket?(receiver)
        return true if IS_A.bind_call(receiver, ::BasicSocket)
        return true if IS_A.bind_call(receiver, Class) && MODULE_SUBCLASS.bind_call(receiver, ::BasicSocket)

        defined?(::Addrinfo) && SAME.bind_call(receiver, ::Addrinfo)
      end

      def bootsnap_index?(file)
        return false unless File.basename(FILE_PATH.bind_call(file)) == "load-path-cache"

        gem = Gem.loaded_specs["bootsnap"] if defined?(Gem)
        return false unless gem

        store = File.join(gem.full_gem_path, "lib/bootsnap/load_path_cache/store.rb")
        caller_locations(2, 12).any? { |frame| frame.absolute_path == store && frame.base_label == "load_data" }
      end

      # SimpleCov records the process and the time for its report, which tests do not read.
      def simplecov?(path)
        gem = Gem.loaded_specs["simplecov"] if defined?(Gem)
        gem && path.start_with?("#{gem.full_gem_path}/")
      end

      # With --rails, ripr copies the test databases during the boot and lets Active Record connect only to the copies.
      # Their contents are compared separately.
      def test_database?
        return false unless @rails

        gem = Gem.loaded_specs["activerecord"] if defined?(Gem)
        adapter = File.join(gem.full_gem_path, "lib/active_record/connection_adapters/postgresql") if gem
        caller_locations(2, 24).any? do |frame|
          path = frame.absolute_path
          path && (path == DATABASE_COPY || (adapter && path.start_with?(adapter)))
        end
      end

      # The debug gem starts its own tracers when an application loads it.
      def debugger?
        gem = Gem.loaded_specs["debug"] if defined?(Gem)
        location = caller_locations(2, 10).find { |frame| frame.absolute_path && frame.absolute_path != __FILE__ }
        gem && location&.absolute_path&.start_with?("#{gem.full_gem_path}/lib/")
      end

      # The caller of a template, not ERB, decides whether the operations of the template belong to the project.
      def erb_path
        @erb_path ||= (::ERB.instance_method(:result).source_location&.first if defined?(::ERB) && ::ERB.method_defined?(:result))
      end

      def project_invocation?(path)
        return true if project_path?(path)

        location = caller_locations(2, 10).find do |frame|
          candidate = frame.absolute_path || frame.path
          candidate != __FILE__ && candidate != path && candidate != erb_path && candidate != "(erb)" &&
            !candidate.start_with?("<internal:")
        end
        location && project_path?(location.absolute_path || location.path)
      end

      def project_path?(path)
        return false unless path

        @project_paths.fetch(path) do
          @project_paths[path] = !path.start_with?("<", "(") && File.expand_path(path, @root).start_with?("#{@root}/")
        end
      end

      def known_script?(path)
        return true if project_path?(path) || path.start_with?(*@runtime_prefixes)
        return false unless defined?(Gem)

        specs = Gem.loaded_specs.values
        specs.any? { |spec| spec.full_require_paths.any? { |root| path.start_with?("#{root}/") } } ||
          # Rails engines load helpers and models from app, and routes from config.
          specs.any? { |spec| path.start_with?("#{spec.full_gem_path}/app/", "#{spec.full_gem_path}/config/") }
      end

      def input_files(boot, features)
        project = Dir.glob(PROJECT_INPUTS, File::FNM_DOTMATCH, base: @root)
        lockfile = Bundler.default_lockfile.to_s if defined?(Bundler) && ENV["BUNDLE_GEMFILE"]
        features += @initial_features.select { |path| project_path?(path) }
        ([boot, lockfile] + project + @sources.keys + @scripts.keys + features).filter_map do |path|
          real_file(path) if path
        end.uniq.sort
      end

      def real_file(path)
        full = File.expand_path(path, @root)
        File.realpath(full) if File.file?(full)
      end

      def digest_file(path)
        Digest::SHA256.file(path).hexdigest
      end

      def digest(value)
        Digest::SHA256.hexdigest(Marshal.dump(value))
      end
    end
  end
end
