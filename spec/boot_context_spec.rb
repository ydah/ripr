# frozen_string_literal: true

require "fileutils"
require "prism"
require "tempfile"
require "tmpdir"
require "ripr/engine/boot_context"
require "ripr/loader"

RSpec.describe Ripr::Engine::BootContext do
  around do |example|
    Dir.mktmpdir("ripr-boot-context") { |root| Dir.chdir(root) { example.run } }
  end

  def fingerprint(boot: "setup.rb", rails: false, sources: [], snapshots: nil)
    context = described_class.new(boot: boot, rails: rails, source_paths: sources)
    loader = Ripr::Loader.new(sources.to_h { |path| [path, File.read(path)] }).install unless sources.empty?
    context.observe { load File.expand_path(boot) }
    context.fingerprint(sqlite_snapshots: snapshots)
  ensure
    loader&.uninstall
  end

  def write(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  it "keeps a repeatable custom boot eligible and hashes its loaded files and environment" do
    write("setup.rb", <<~RUBY)
      load File.join(__dir__, "helpers", "settings.rb")
      File.read(File.join(__dir__, "settings.yml"))
      ENV.fetch("RIPR_BOOT_SECRET", nil)
    RUBY
    write("helpers/settings.rb", "'one'\n")
    write("settings.yml", "enabled: true\n")
    initial = fingerprint

    expect(initial).to match(/\A[a-f0-9]{64}\z/)
    expect(fingerprint).to eq(initial)
    write("helpers/settings.rb", "'two'\n")
    changed_load = fingerprint
    expect(changed_load).not_to eq(initial)
    write("settings.yml", "enabled: false\n")
    changed_input = fingerprint
    expect(changed_input).not_to eq(changed_load)

    ENV["RIPR_BOOT_SECRET"] = "private boot token"
    changed_environment = fingerprint
    expect(changed_environment).to match(/\A[a-f0-9]{64}\z/)
    expect(changed_environment).not_to eq(changed_input)
    expect(changed_environment).not_to include("private boot token")
  ensure
    ENV.delete("RIPR_BOOT_SECRET")
  end

  it "names the operation that prevents the reuse of results and its place in the project" do
    write("clock.rb", "# frozen_string_literal: true\n\nBOOT_TIMES = [Time.now].freeze unless defined?(BOOT_TIMES)\n")
    write("setup.rb", "require_relative 'clock'\nRandom.rand\n")
    write("pure.rb", "1\n")
    contexts = %w[setup.rb pure.rb].map do |boot|
      described_class.new(boot:, rails: false).tap do |context|
        context.observe { load File.expand_path(boot) }
        context.fingerprint
      end
    end
    expect(contexts.map(&:obstacle)).to eq(["Time.now at clock.rb:3", nil])
  end

  it "keeps a boot eligible that evaluates blocks and reads the current thread" do
    write("setup.rb", "Class.new.class_eval { def value = 1 }\n''.instance_eval { size }\nThread.current[:ripr_boot] = nil\n")
    expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)
  end

  it "ignores the variables that CI sets to a new value for each run" do
    run_id = ENV.fetch("GITHUB_RUN_ID", nil)
    write("setup.rb", "ENV.to_h\n")
    fingerprints = %w[1 2].map do |id|
      ENV["GITHUB_RUN_ID"] = id
      fingerprint
    end
    expect(fingerprints).to match([a_string_matching(/\A[a-f0-9]{64}\z/)] * 2)
    expect(fingerprints.uniq.size).to eq(1)
  ensure
    ENV["GITHUB_RUN_ID"] = run_id
  end

  it "tracks dirty and untracked configuration, fixtures, schema, and lockfiles" do
    write("setup.rb", "true\n")
    previous = fingerprint

    %w[config/.local.yml db/schema.rb db/structure.sql test/fixtures/widgets.yml Gemfile.lock].each do |path|
      write(path, "first\n")
      added = fingerprint
      expect(added).not_to eq(previous)
      write(path, "changed\n")
      previous = fingerprint
      expect(previous).not_to eq(added)
    end
  end

  it "tracks external file contents actually consumed by a boot file" do
    Tempfile.create do |external|
      external.write("first\n")
      external.flush
      write("setup.rb", "File.binread(#{external.path.dump})\n")
      first = fingerprint
      expect(first).to match(/\A[a-f0-9]{64}\z/)
      File.write(external.path, "second\n")
      expect(fingerprint).not_to eq(first)
    end
  end

  it "tracks application data even when its filename and reader resemble the Bootsnap index" do
    write("setup.rb", "true\n")
    reader = Object.new
    def reader.load_data(file) = file.readpartial(16)

    fingerprint_for = lambda do |contents|
      write("load-path-cache", contents)
      context = described_class.new(boot: "setup.rb", rails: false)
      File.open("load-path-cache", "rb") do |file|
        context.observe do
          load File.expand_path("setup.rb")
          reader.load_data(file)
        end
      end
      context.fingerprint
    end

    initial = fingerprint_for.call("first\n")
    expect(initial).to match(/\A[a-f0-9]{64}\z/)
    expect(fingerprint_for.call("first\n")).to eq(initial)

    changed = fingerprint_for.call("other\n")
    expect(changed).to match(/\A[a-f0-9]{64}\z/)
    expect(changed).not_to eq(initial)
  end

  it "tracks directory entries returned to the boot script by glob and bracket queries" do
    Dir.mktmpdir do |external|
      pattern = File.join(external, "*.yml")
      %i[glob []].each do |query|
        write("setup.rb", "Dir.#{query}(#{pattern.dump})\n")
        initial = fingerprint
        expect(initial).to match(/\A[a-f0-9]{64}\z/)
        expect(fingerprint).to eq(initial)

        added = File.join(external, "#{query}.yml")
        File.write(added, "enabled: true\n")
        expect(fingerprint).not_to eq(initial)
      end
    end
  end

  it "declines to reuse results after a boot query exceeds the entry limit" do
    write("state/entry", "true\n")
    write("setup.rb", "Dir.glob(Array.new(16_384, 'state/entry'))\n")
    expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)

    write("setup.rb", "Dir.glob(Array.new(16_385, 'state/entry'))\n")
    expect(fingerprint).to be_nil
  end

  ["|entry| entry", "break true", "break []"].each do |body|
    it "treats a boot glob with #{body.inspect} as opaque" do
      write("external/settings.yml", "enabled: true\n")
      write("setup.rb", "Dir.glob('external/*.yml') { #{body} }\n")

      expect(fingerprint).to be_nil
    end
  end

  it "tracks file sizes and directory entries consumed outside the project input globs" do
    write("setup.rb", "Dir.children('state')\nFile.size('state/settings')\n")
    write("state/settings", "first\n")
    initial = fingerprint
    expect(initial).to match(/\A[a-f0-9]{64}\z/)

    write("state/settings", "longer contents\n")
    changed_size = fingerprint
    expect(changed_size).to match(/\A[a-f0-9]{64}\z/)
    expect(changed_size).not_to eq(initial)
    write("state/extra", "new entry\n")
    changed_entries = fingerprint
    expect(changed_entries).to match(/\A[a-f0-9]{64}\z/)
    expect(changed_entries).not_to eq(changed_size)
  end

  it "declines reuse when a loaded script changes or disappears after boot" do
    write("setup.rb", "load File.join(__dir__, 'helper.rb')\n")
    write("helper.rb", "true\n")
    context = described_class.new(boot: "setup.rb", rails: false)
    context.observe { load File.expand_path("setup.rb") }
    expect(context.fingerprint).to match(/\A[a-f0-9]{64}\z/)

    write("helper.rb", "false\n")
    expect(context.fingerprint).to be_nil

    write("helper.rb", "true\n")
    expect(context.fingerprint).to match(/\A[a-f0-9]{64}\z/)
    File.delete("helper.rb")
    expect(context.fingerprint).to be_nil
  end

  it "declines reuse when boot consumes a non-file IO stream" do
    write("setup.rb", "true\n")
    context = described_class.new(boot: "setup.rb", rails: false)
    IO.pipe do |reader, writer|
      writer.write("1")
      read = context.observe do
        load File.expand_path("setup.rb")
        reader.read(1)
      end
      expect(read).to eq("1")
    end
    expect(context.fingerprint).to be_nil
  end

  it "ignores the time that SimpleCov records, but not that of other gems" do
    Dir.mktmpdir do |dependency|
      dependency = File.realpath(dependency)
      library = File.join(dependency, "lib", "library.rb")
      write(library, "[Process.clock_gettime(Process::CLOCK_REALTIME), Time.now]\n")
      write("setup.rb", "load #{library.dump}\n")
      loaded_specs = Gem.loaded_specs
      fingerprints = %w[simplecov another-gem].map do |name|
        gem_spec = Gem::Specification.new(name, "1.0.0")
        gem_spec.full_gem_path = dependency
        allow(Gem).to receive(:loaded_specs).and_return(loaded_specs.except("simplecov").merge(name => gem_spec))
        fingerprint
      end
      expect(fingerprints).to match([a_string_matching(/\A[a-f0-9]{64}\z/), nil])
    end
  end

  it "ignores the tracers that the debug gem starts, but not those of other gems" do
    Dir.mktmpdir do |dependency|
      dependency = File.realpath(dependency)
      library = File.join(dependency, "lib", "library.rb")
      write(library, "TracePoint.new(:raise) {}.enable {}\n")
      write("setup.rb", "load #{library.dump}\n")
      loaded_specs = Gem.loaded_specs
      fingerprints = %w[debug another-gem].map do |name|
        gem_spec = Gem::Specification.new(name, "1.0.0")
        gem_spec.full_gem_path = dependency
        allow(Gem).to receive(:loaded_specs).and_return(loaded_specs.except("debug").merge(name => gem_spec))
        fingerprint
      end
      expect(fingerprints).to match([a_string_matching(/\A[a-f0-9]{64}\z/), nil])
    end
  end

  it "keeps a boot eligible that stores the process ID to notice a fork" do
    write("setup.rb", "BOOT_PROCESS = Process.pid unless defined?(BOOT_PROCESS)\nProcess.pid == BOOT_PROCESS\n")
    expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)
  end

  it "keeps a boot eligible that delegates methods with Forwardable" do
    write("setup.rb", "require 'forwardable'\nClass.new { extend Forwardable; def_delegators :@items, :size, :first }\n")
    expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)
  end

  it "ignores the encodings that Ruby loads on demand, but not other extensions" do
    write("setup.rb", "$LOADED_FEATURES.concat(Thread.current[:ripr_features])\n")
    loaded = $LOADED_FEATURES.dup
    extensions = Dir.glob("#{RbConfig::CONFIG['rubyarchdir']}/**/*.#{RbConfig::CONFIG['DLEXT']}") - loaded
    encodings, others = extensions.partition { |path| path.include?("/enc/") }
    without, encoding, other = [[], encodings.first(1), others.first(1)].map do |features|
      Thread.current[:ripr_features] = features
      fingerprint.tap { $LOADED_FEATURES.replace(loaded) }
    end
    expect(encoding).to eq(without)
    expect(other).not_to eq(without)
  ensure
    Thread.current[:ripr_features] = nil
  end

  it "compares the code of ERB templates and declines reuse when they read the time or random values" do
    Dir.mktmpdir do |dependency|
      dependency = File.realpath(dependency)
      library = File.join(dependency, "lib", "library.rb")
      write(library, "module RiprTemplateRandom; def self.read = Random.rand; end\n")
      gem_spec = Gem::Specification.new("template-random", "1.0.0")
      gem_spec.full_gem_path = dependency
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge("template-random" => gem_spec))
      fingerprints = ["<%= 1 %>", "<%= 2 %>", "<%= Time.now %>", "<%= Random.rand %>", "<%= RiprTemplateRandom.read %>"].map do |template|
        write("setup.rb", "require 'erb'\nload #{library.dump}\nERB.new(File.read('template.erb')).result\n")
        write("template.erb", template)
        fingerprint
      end
      expect(fingerprints).to match([a_string_matching(/\A[a-f0-9]{64}\z/), a_string_matching(/\A[a-f0-9]{64}\z/), nil, nil, nil])
      expect(fingerprints[0]).not_to eq(fingerprints[1])
    end
  end

  it "ignores the order of the methods that a gem defines in one script, but not their contents" do
    Dir.mktmpdir do |dependency|
      dependency = File.realpath(dependency)
      library = File.join(dependency, "lib", "library.rb")
      write(library, "Module.new.module_eval(Thread.current[:ripr_methods].join(';'))\n")
      write("setup.rb", "load #{library.dump}\n")
      gem_spec = Gem::Specification.new("delegating-gem", "1.0.0")
      gem_spec.full_gem_path = dependency
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge("delegating-gem" => gem_spec))
      first, reordered, changed = [["def a();  1;end", "def b();  2;end"], ["def b();  2;end", "def a();  1;end"],
                                   ["def a();  2;end", "def b();  1;end"]].map do |methods|
        Thread.current[:ripr_methods] = methods
        fingerprint
      end
      expect(first).to match(/\A[a-f0-9]{64}\z/)
      expect(reordered).to eq(first)
      expect(changed).not_to eq(first)
    ensure
      Thread.current[:ripr_methods] = nil
    end
  end

  it "allows the PostgreSQL connections of Active Record only when Rails isolates them" do
    Dir.mktmpdir do |dependency|
      dependency = File.realpath(dependency)
      gem_spec = Gem::Specification.new("activerecord", "1.0.0")
      gem_spec.full_gem_path = dependency
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge("activerecord" => gem_spec))
      fingerprints = %w[postgresql_adapter other].map do |name|
        script = File.join(dependency, "lib/active_record/connection_adapters/#{name}.rb")
        write(script, "Random.rand\n")
        write("setup.rb", "load #{script.dump}\n")
        [fingerprint(rails: true, snapshots: []), fingerprint]
      end
      expect(fingerprints).to match([[a_string_matching(/\A[a-f0-9]{64}\z/), nil], [nil, nil]])
    end
  end

  it "leaves scripts outside a loaded gem's Ruby require paths, app, and config directories opaque" do
    Dir.mktmpdir do |dependency|
      dependency = File.realpath(dependency)
      gem_spec = Gem::Specification.new("boot-dependency", "1.0.0")
      gem_spec.full_gem_path = dependency
      allow(Gem).to receive(:loaded_specs).and_return(Gem.loaded_specs.merge(gem_spec.name => gem_spec))

      library = File.join(dependency, "lib", "boot_dependency.rb")
      write(library, "true\n")
      write("setup.rb", "load #{library.dump}\n")
      expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)

      %w[app/helpers/boot_helper.rb config/routes.rb].each do |name|
        engine_script = File.join(dependency, name)
        engine_fingerprints = %w[true false].map do |body|
          write(engine_script, "#{body}\n")
          write("setup.rb", "load #{engine_script.dump}\n")
          fingerprint
        end
        expect(engine_fingerprints).to match([a_string_matching(/\A[a-f0-9]{64}\z/)] * 2)
        expect(engine_fingerprints.uniq.size).to eq(2)
      end

      write("setup.rb", "load #{library.dump}\n")
      write(library, "Class.new.class_eval($ripr_boot_script)\n")
      definitions = ["def value = 1", "def value = 2"].map do |script|
        $ripr_boot_script = script # rubocop:disable Style/GlobalVars
        fingerprint
      end
      expect(definitions).to match([a_string_matching(/\A[a-f0-9]{64}\z/)] * 2)
      expect(definitions.uniq.size).to eq(2)
      write(library, "$ripr_boot_script.each { |script| Class.new.class_eval(script) }\n")
      orders = [["def one = 1", "def two = 2"], ["def two = 2", "def one = 1"]].map do |scripts|
        $ripr_boot_script = scripts # rubocop:disable Style/GlobalVars
        fingerprint
      end
      expect(orders).to match([a_string_matching(/\A[a-f0-9]{64}\z/)] * 2)
      expect(orders.uniq.size).to eq(1)
      write(library, "eval('true')\n")
      expect(fingerprint).to be_nil

      helper = File.join(dependency, "helper.rb")
      write(helper, "true\n")
      write("setup.rb", "load #{helper.dump}\n")
      expect(fingerprint).to be_nil
    end
  end

  it "leaves dynamic processes, application time, randomness, and string evaluation opaque" do
    operations = ["system(RbConfig.ruby, '-e', 'exit 0')", "Time.now", "Thread.new {}.join", "eval('true')", "binding.eval('true')",
                  "String.class_eval('true')", "''.instance_eval('true')", "String.class_eval { Time.now }", "[1, 2].sample",
                  "[1, 2].shuffle", "[1, 2].shuffle!"]
    operations.each do |code|
      write("setup.rb", "#{code}\n")
      expect(fingerprint).to be_nil
    end
  end

  ["Time.now", "Dir.glob('setup.rb') { |path| path }"].each do |operation|
    it "stops tracing the rest of boot after #{operation} prevents cache reuse" do
      write("setup.rb", "#{operation}\n")
      traces = []
      allow(TracePoint).to receive(:new).and_wrap_original do |constructor, *events, &callback|
        constructor.call(*events, &callback).tap { |trace| traces << trace }
      end
      context = described_class.new(boot: "setup.rb", rails: false)

      active_traces = context.observe do
        load File.expand_path("setup.rb")
        traces.select(&:enabled?)
      end

      expect(traces).not_to be_empty
      expect(active_traces).to be_empty
      expect(context.fingerprint).to be_nil
    end
  end

  it "rejects application file operations whose yielded values cannot be observed" do
    write("source.yml", "enabled: true\n")
    write("setup.rb", "File.foreach('source.yml') { |line| line }\n")
    expect(fingerprint).to be_nil
  end

  it "refuses boot code that introspects method bodies or starts a tracer" do
    write("helper.rb", "true\n")
    operations = ["RubyVM::InstructionSequence.of(method(:puts))", "TracePoint.new(:call) {}.enable {}",
                  "Thread.current.set_trace_func(nil)", "RubyVM::AbstractSyntaxTree.parse_file('helper.rb')",
                  "Prism.parse_file('helper.rb')", "RubyVM::InstructionSequence.compile('true').disasm",
                  "RubyVM::InstructionSequence.compile('true').to_binary"]
    operations.each do |code|
      write("setup.rb", "#{code}\n")
      expect(fingerprint).to be_nil
    end
  end

  it "lets a gem look up its own instructions but not those of the project, and names the gem" do
    Dir.mktmpdir("ripr-gem") do |directory|
      library = File.join(directory, "gems/compiler-1.0/lib/compiler.rb")
      FileUtils.mkdir_p(File.dirname(library))
      File.write(library, "module Compiler\n  def self.check(target) = RubyVM::InstructionSequence.of(target)\nend\n")
      load library
      write("setup.rb", "Compiler.check(Compiler.method(:check))\nCompiler.check(method(:puts))\n")
      expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)

      write("setup.rb", "def self.own = 1\nCompiler.check(method(:own))\n")
      context = described_class.new(boot: "setup.rb", rails: false)
      context.observe { load File.expand_path("setup.rb") }
      expect(context.obstacle).to eq("RubyVM::InstructionSequence.of in compiler-1.0/lib/compiler.rb:2 at setup.rb:2")
    ensure
      Object.send(:remove_const, :Compiler) if Object.const_defined?(:Compiler)
    end
  end

  it "refuses boot code that registers a global method tracer" do
    write("setup.rb", "set_trace_func(proc {})\n")

    expect(fingerprint).to be_nil
  ensure
    set_trace_func(nil)
  end

  it "keeps ordinary parser and application calls eligible for boot reuse" do
    write("setup.rb", <<~RUBY)
      Prism.parse('true')
      RubyVM::AbstractSyntaxTree.parse('true')
      RubyVM::InstructionSequence.compile('true').label
      Class.new { def enable = true }.new.enable
      Class.new { def rand(limit) = limit }.new.rand(7)
    RUBY

    initial = fingerprint
    expect(initial).to match(/\A[a-f0-9]{64}\z/)
    expect(fingerprint).to eq(initial)
  end

  it "keeps graph-managed methods out of the boot digest until boot executes them" do
    write("setup.rb", "load File.join(__dir__, 'lib/sample.rb')\n")
    write("lib/sample.rb", "def ripr_boot_example; 1; end\n")
    sources = ["lib/sample.rb"]
    initial = fingerprint(sources: sources)
    write("lib/sample.rb", "def ripr_boot_example; 2; end\n")
    expect(fingerprint(sources: sources)).to eq(initial)

    write("setup.rb", "load File.join(__dir__, 'lib/sample.rb')\nripr_boot_example\n")
    called = fingerprint(sources: sources)
    write("lib/sample.rb", "def ripr_boot_example; 3; end\n")
    expect(fingerprint(sources: sources)).not_to eq(called)
  ensure
    Object.send(:remove_method, :ripr_boot_example) if Object.private_method_defined?(:ripr_boot_example, false)
  end

  it "requires observed Rails boot and fingerprints both prepared snapshots" do
    boot = "config/environment.rb"
    write(boot, "true\n")
    context = described_class.new(boot: nil, rails: true)
    expect(context.fingerprint(sqlite_snapshots: [])).to be_nil
    context.observe { load File.expand_path(boot) }
    expect(context.fingerprint).to be_nil
    expect(context.fingerprint(sqlite_snapshots: [])).to match(/\A[a-f0-9]{64}\z/)

    Dir.mktmpdir("ripr-rails-snapshots") do |directory|
      snapshots = %w[pristine ready].map { |name| File.join(directory, name) }
      snapshots.each { |path| File.write(path, "starting database state\n") }
      first = context.fingerprint(sqlite_snapshots: snapshots)
      expect(first).to match(/\A[a-f0-9]{64}\z/)
      File.write(snapshots.first, "modified pristine state\n")
      second = context.fingerprint(sqlite_snapshots: snapshots)
      expect(second).not_to eq(first)
      File.write(snapshots.last, "modified ready state\n")
      expect(context.fingerprint(sqlite_snapshots: snapshots)).not_to eq(second)
    end
  end

  it "declines reuse when boot uses socket classes or a socket instance" do
    require "socket"

    write("setup.rb", "Class.new { def self.start = :ready }.start\n")
    expect(fingerprint).to match(/\A[a-f0-9]{64}\z/)

    [Addrinfo, Socket].each do |type|
      write("setup.rb", "#{type}.getaddrinfo('127.0.0.1', 1, :INET, :STREAM, 0, Socket::AI_NUMERICHOST)\n")
      expect(fingerprint).to be_nil
    end

    write("setup.rb", "true\n")
    context = described_class.new(boot: "setup.rb", rails: false)
    Socket.pair(:UNIX, :STREAM, 0) do |writer, reader|
      sent = context.observe do
        load File.expand_path("setup.rb")
        writer.send("x", 0)
      end
      expect(sent).to eq(1)
      expect(reader.recv_nonblock(1)).to eq("x")
    end
    expect(context.fingerprint).to be_nil
  end
end
