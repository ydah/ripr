# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

if ENV["RIPR_TEST_RAILS"]
  RSpec.describe "Rails integration" do
    let(:lib) { File.expand_path("../lib", __dir__) }
    let(:fixture) { File.expand_path("../test/fixtures/projects/rails_app", __dir__) }
    let(:executable) { File.expand_path("../exe/ripr", __dir__) }

    def with_rails_project
      Dir.mktmpdir("ripr-rails-spec") do |directory|
        FileUtils.cp_r(File.join(fixture, "."), directory)
        yield directory
      end
    end

    def cache_snapshot(directory, *options, url: nil)
      environment = { "RAILS_ENV" => nil, "RACK_ENV" => nil, "DISABLE_SPRING" => nil, "DATABASE_URL" => nil,
                      "PRIMARY_DATABASE_URL" => nil, "RIPR_TEST_DATABASE_URL" => url, "RIPR_BOOT_SECRET" => "test secret value" }
      output, error, status = Open3.capture3(environment, RbConfig.ruby, executable, *options, "--rails", "--jobs", "1",
                                             "--operators", "comparison", "--reporter", "agent", chdir: directory)
      expect(status.success?).to be(true), "#{output}\n#{error}"
      snapshot = File.read(File.join(directory, ".ripr/snapshot.json"))
      expect(snapshot).not_to include("test secret value")
      JSON.parse(snapshot)
    end

    def run_fixture(script, url: nil)
      with_rails_project do |directory|
        environment = { "RAILS_ENV" => nil, "RACK_ENV" => nil, "DISABLE_SPRING" => "0", "RIPR_TEST_DATABASE_URL" => url,
                        "DATABASE_URL" => nil, "PRIMARY_DATABASE_URL" => nil }
        output, error, status = Open3.capture3(environment, RbConfig.ruby, "-I", lib, "-e", script, chdir: directory)
        expect(status.success?).to be(true), "#{output}\n#{error}"
        JSON.parse(output)
      end
    end

    it "reuses Rails SQLite results and invalidates changed startup and database inputs" do
      require "sqlite3"

      with_rails_project do |directory|
        initial = cache_snapshot(directory)
        expect(initial.fetch("metrics")).to include("baseline_tests_run" => 1, "reused" => 0)
        cache_snapshot(directory)
        unchanged = cache_snapshot(directory)
        expect(unchanged.fetch("metrics")).to include("baseline_tests_run" => 0, "reused" => 1)

        %w[config/initializers/cache_test.rb db/schema.rb test/fixtures/widgets.yml test/cache_helper.rb].each do |path|
          full_path = File.join(directory, path)
          FileUtils.mkdir_p(File.dirname(full_path))
          File.write(full_path, "# changed cache input\n")
          expect(cache_snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 1, "reused" => 0)
        end

        SQLite3::Database.new(File.join(directory, "test.sqlite3")) do |database|
          database.execute("CREATE TABLE seed_marker (id integer)")
        end
        expect(cache_snapshot(directory).fetch("metrics")).to include("baseline_tests_run" => 1, "reused" => 0)
      end
    end

    it "reuses results for a database that differs only in its creation time" do
      require "sqlite3"

      with_rails_project do |directory|
        prepare = lambda do |checksum, time|
          path = File.join(directory, "test.sqlite3")
          FileUtils.rm_f(path)
          SQLite3::Database.new(path) do |database|
            database.execute("CREATE TABLE ar_internal_metadata (key varchar PRIMARY KEY, value varchar, " \
                             "created_at datetime(6) NOT NULL, updated_at datetime(6) NOT NULL)")
            database.execute("INSERT INTO ar_internal_metadata VALUES ('schema_sha1', ?, ?, ?)", [checksum, time, time])
          end
          cache_snapshot(directory).fetch("metrics").fetch("reused")
        end

        prepare.call("zero", "2026-01-01 00:00:00.000001") # fills the Bootsnap cache
        expect(prepare.call("one", "2026-01-01 00:00:00.000001")).to eq(0)
        expect(prepare.call("one", "2026-01-02 00:00:00.000002")).to eq(1)
        expect(prepare.call("two", "2026-01-02 00:00:00.000002")).to eq(0)
      end
    end

    it "reuses independent Rails results across same-layout method body edits" do
      with_rails_project do |directory|
        source = File.join(directory, "app/models/widget.rb")
        File.write(source, File.read(source).sub(/\nend\n\z/, <<~RUBY))

            def overstocked?
              stock >= 12
            end
          end
        RUBY
        test = File.join(directory, "test/widget_test.rb")
        File.write(test, File.read(test).sub(/\nend\n\z/, <<~RUBY))

            def test_overstocked
              assert Widget.new(stock: 12).overstocked?
            end
          end
        RUBY

        cache_snapshot(directory, "--call-graph-reuse")
        cache_snapshot(directory, "--call-graph-reuse")
        File.write(source, File.read(source).sub("stock >= 12", "stock >= 11"))
        after = cache_snapshot(directory, "--call-graph-reuse")
        expect(after.fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 1)
        expect(after.fetch("mutants").values.select { |mutant| mutant["reused"] }.map { |mutant| mutant.fetch("subject") })
          .to eq(["Widget#stocked?"])

        File.open(test, "a") { |file| file.puts("\nWidget.new(stock: 12).overstocked?") }
        cache_snapshot(directory, "--call-graph-reuse")
        File.write(source, File.read(source).sub("stock >= 11", "stock >= 10"))
        expect(cache_snapshot(directory, "--call-graph-reuse").fetch("metrics")).to include("baseline_tests_run" => 2, "reused" => 0)
      end
    end

    it "rejects an explicit reconnect to the original test database" do
      message = run_fixture(<<~RUBY)
        require "ripr/integration/rails"
        rails = Ripr::Integration::Rails.new
        rails.prepare
        rails.boot
        begin
          ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: "test.sqlite3")
          puts JSON.generate(nil)
        rescue ArgumentError => error
          puts JSON.generate(error.message)
        ensure
          rails.close
        end
      RUBY
      expect(message).to include("isolated Rails test database")
    end

    it "runs static Rails mutations and verifies kills through the CLI" do
      code, summary, mutations, created_test_database = run_fixture(<<~RUBY)
        require "ripr/cli"
        require "stringio"

        output = StringIO.new
        args = %w[--rails --static --verify-killed --operators integer_literal --jobs 2 --reporter agent]
        status = Ripr::CLI.start(args, stdout: output)
        snapshot = JSON.parse(File.read(".ripr/snapshot.json"))
        puts JSON.generate([status, JSON.parse(output.string).fetch("summary"), snapshot.fetch("mutants").values,
                            File.exist?("test.sqlite3")])
      RUBY

      expect(code).to eq(0)
      expect(summary).to include("killed" => 2, "timeout" => 0, "error" => 0)
      expect(mutations).to all(include("static" => true, "status" => "killed", "killed_by" => "WidgetTest#test_stocked"))
      expect(created_test_database).to be(false)
    end

    it "uses both configured Rails workers for ordinary mutation trials" do
      status, report, workers = run_fixture(<<~'RUBY')
        require "ripr/cli"
        require "stringio"

        File.open("app/models/widget.rb", "a") do |file|
          file.puts "class Widget; def available? = stock >= 1; end"
        end
        File.write("test/widget_test.rb", <<~'TEST')
          require_relative "../config/environment"
          require "rails/test_help"

          class WidgetTest < ActiveSupport::TestCase
            setup do
              @widget = Widget.find_by!(label: "booted")
              @widget.stock = 1
              File.write("worker-#{ENV.fetch('TEST_ENV_NUMBER')}", "")
            end

            def test_stocked = assert(@widget.stocked?)
            def test_available = assert(@widget.available?)
          end
        TEST

        output = StringIO.new
        args = %w[--rails --jobs 2 --operators comparison --reporter agent]
        status = Ripr::CLI.start(args, stdout: output)
        puts JSON.generate([status, JSON.parse(output.string), Dir.glob("worker-*")])
      RUBY

      expect(status).to eq(0)
      expect(report.fetch("summary")).to include("killed" => 2, "error" => 0, "timeout" => 0, "survived" => 0)
      expect(workers).to contain_exactly("worker-", "worker-2")
    end

    it "diagnoses method exits in both Rails workers and keeps each test selection in one of them" do
      report, slots = run_fixture(<<~'RUBY')
        require "ripr/cli"
        require "stringio"

        File.open("app/models/widget.rb", "a") do |file|
          file.puts "class Widget; def restock = self.stock = 5; def sell = self.stock = 0; end"
        end
        File.write("test/widget_test.rb", <<~'TEST')
          require_relative "../config/environment"
          require "rails/test_help"

          class WidgetTest < ActiveSupport::TestCase
            setup { File.write("slots", "#{name} #{ENV.fetch('TEST_ENV_NUMBER').inspect}\n", mode: "a") }

            def test_restock = Widget.new.restock
            def test_sell = Widget.new.sell
          end
        TEST

        output = StringIO.new
        Ripr::CLI.start(%w[--rails --jobs 2 --operators return_nil --reporter agent-v2], stdout: output)
        puts JSON.generate([JSON.parse(output.string), File.readlines("slots", chomp: true).map(&:split)])
      RUBY

      expect(report.fetch("gaps").to_h { |gap| gap.values_at("subject", "stage") })
        .to include("Widget#restock" => "not_revealed", "Widget#sell" => "not_revealed")
      diagnosis_slots = slots.group_by(&:first).transform_values { |runs| runs.last(3).map(&:last).uniq }
      expect(diagnosis_slots.keys).to contain_exactly("test_restock", "test_sell")
      expect(diagnosis_slots.values).to contain_exactly(['""'], ['"2"'])
    end

    it "splits the baseline across Rails workers with separate databases" do
      status, report, tests = run_fixture(<<~'RUBY')
        require "ripr/cli"
        require "stringio"

        File.write("test/widget_test.rb", <<~'TEST')
          require_relative "../config/environment"
          require "rails/test_help"

          class WidgetTest < ActiveSupport::TestCase
            self.use_transactional_tests = false

            %w[first second].each do |name|
              define_method("test_#{name}") do
                labels = Widget.order(:id).pluck(:label)
                Widget.create!(label: name, stock: 1)
                File.write("tests.log", "#{ENV.fetch('TEST_ENV_NUMBER')}:#{labels.join(',')}\n", mode: "a")
                assert Widget.new(stock: 1).stocked?
              end
            end
          end
        TEST

        output = StringIO.new
        status = Ripr::CLI.start(%w[--rails --jobs 2 --operators comparison --reporter agent], stdout: output)
        puts JSON.generate([status, JSON.parse(output.string), File.readlines("tests.log", chomp: true)])
      RUBY

      expect(status).to eq(0)
      expect(report.dig("run", "metrics")).to include("baseline_tests_run" => 2)
      expect(tests.first(2)).to contain_exactly(":booted", "2:booted")
    end

    it "restores the same Rails test database and worker identity on repeated baselines" do
      code, report, created_test_database = run_fixture(<<~RUBY)
        require "ripr/cli"
        require "stringio"

        File.open("app/models/widget.rb", "a") do |file|
          file.puts <<~MODEL
            class Widget
              def available?
                stock >= 1
              end
            end
          MODEL
        end
        File.write("test/widget_test.rb", <<~TEST)
          require_relative "../config/environment"
          require "rails/test_help"

          class WidgetTest < ActiveSupport::TestCase
            self.use_transactional_tests = false

            def test_stocked
              assert_equal "", ENV.fetch("TEST_ENV_NUMBER")
              assert_equal ["booted"], Widget.order(:id).pluck(:label)
              Widget.create!(label: "worker write", stock: 1)
              Widget.new(stock: 1).stocked?
            end

            def test_available
              assert_equal "", ENV.fetch("TEST_ENV_NUMBER")
              Widget.new(stock: 1).available?
            end
          end
        TEST

        output = StringIO.new
        args = %w[--rails --baseline-runs 2 --operators comparison --jobs 2 --reporter agent]
        status = Ripr::CLI.start(args, stdout: output)
        puts JSON.generate([status, JSON.parse(output.string), File.exist?("test.sqlite3")])
      RUBY

      expect(code).to eq(0)
      expect(report.fetch("run").fetch("metrics")).to include("baseline_tests_run" => 4, "reused" => 0)
      expect(report.fetch("summary")).to include("killed" => 0, "survived" => 2, "timeout" => 0, "error" => 0)
      expect(created_test_database).to be(false)
    end

    it "diagnoses zero products using the booted Rails worker database" do
      status, report, created_test_database = run_fixture(<<~RUBY)
        require "ripr/cli"
        require "stringio"
        require "timeout"

        File.open("app/models/widget.rb", "a") do |file|
          file.puts <<~MODEL
            class Widget
              Duration = Struct.new(:seconds)

              def duration(minute)
                Duration.new(minute * 60)
              end

              def worker_duration(minute)
                Duration.new(minute * 60)
              end
            end
          MODEL
        end

        File.write("test/widget_test.rb", <<~TEST)
          require_relative "../config/environment"
          require "rails/test_help"

          class WidgetTest < ActiveSupport::TestCase
            self.use_transactional_tests = false

            def test_zero_duration
              assert_equal ["booted"], Widget.where(label: ["booted", "duration write"]).pluck(:label)
              widget = Widget.find_by!(label: "booted")
              assert_equal 0, widget.duration(0).seconds
              Widget.create!(label: "duration write", stock: 1)
            end

            def test_worker_duration
              assert_equal ["booted"], Widget.where(label: ["booted", "worker write"]).pluck(:label)
              widget = Widget.find_by!(label: "booted")
              minute = ENV.fetch("TEST_ENV_NUMBER").empty? ? 0 : 3
              assert_instance_of Widget::Duration, widget.worker_duration(minute)
              Widget.create!(label: "worker write", stock: 1)
            end
          end
        TEST

        output = StringIO.new
        args = %w[--rails --jobs 2 --operators arithmetic,integer_literal --reporter agent-v2]
        status = Timeout.timeout(30) { Ripr::CLI.start(args, stdout: output) }
        puts JSON.generate([status, JSON.parse(output.string), File.exist?("test.sqlite3")])
      RUBY

      expect(status).to eq(0)
      gaps = report.fetch("gaps").select { |gap| gap.fetch("original") == "60" }
      expect(gaps.map { |gap| gap.fetch("subject") }.tally).to eq("Widget#duration" => 3, "Widget#worker_duration" => 3)
      expect(gaps).to all(include("stage" => "not_propagated", "suggested_inputs" => [[3, 60]],
                                  "hint" => a_string_including("native Integer")))
      expect(created_test_database).to be(false)
    end

    it "switches a Rails scope's lambda body without static mutations" do
      status, mutants = run_fixture(<<~RUBY)
        require "ripr/cli"
        require "stringio"

        model = "app/models/widget.rb"
        File.write(model, File.read(model).sub("  MINIMUM_STOCK = 1", <<~SCOPE))
          MINIMUM_STOCK = 1
          minimum = 10
          scope :enough_stock, ->(extra: 2) { where(stock: minimum + extra) }
        SCOPE
        test = "test/widget_test.rb"
        File.write(test, File.read(test).sub("  def test_stocked", <<~TEST))
          def test_stocked
            assert_equal ["booted"], Widget.enough_stock.pluck(:label)
        TEST
        output = StringIO.new
        code = Ripr::CLI.start(%w[--rails --jobs 1 --operators arithmetic --reporter agent], stdout: output)
        snapshot = JSON.parse(File.read(".ripr/snapshot.json"))
        puts JSON.generate([code, snapshot.fetch("mutants").values])
      RUBY

      expect(status).to eq(0)
      expect(mutants).to contain_exactly(
        include("subject" => "Widget#<lambda>", "status" => "killed", "load_reached" => false, "killed_by" => "WidgetTest#test_stocked")
      )
    end

    it "copies captured SQLite snapshots without acquiring a database lock" do
      counts = run_fixture(<<~RUBY)
        require "ripr/integration/rails_database"
        require "sqlite3"
        require "fileutils"
        require "json"

        FileUtils.mkdir_p("isolated")
        SQLite3::Database.new("test.sqlite3") do |original|
          original.execute("PRAGMA journal_mode = WAL")
          original.execute("PRAGMA wal_autocheckpoint = 0")
          original.execute("CREATE TABLE widgets (id INTEGER)")
          original.execute("INSERT INTO widgets VALUES (1)")
          database = Ripr::Integration::RailsDatabase::SQLite.new({ database: "test.sqlite3" }, Dir.pwd, "isolated", 0)
          SQLite3::Database.new(database.parent) { |parent| parent.execute("INSERT INTO widgets VALUES (2)") }
          database.capture

          counts = []
          SQLite3::Database.new("isolated/database-0-ready") do |snapshot|
            snapshot.execute("PRAGMA journal_mode = DELETE")
            snapshot.execute("BEGIN EXCLUSIVE")
            worker = database.worker(0, fresh_boot: false)
            SQLite3::Database.new(worker) { |copy| counts << copy.get_first_value("SELECT count(*) FROM widgets") }
          end
          pristine = database.worker(0, fresh_boot: true)
          SQLite3::Database.new(pristine) { |copy| counts << copy.get_first_value("SELECT count(*) FROM widgets") }
          puts JSON.generate(counts << original.get_first_value("SELECT count(*) FROM widgets"))
        end
      RUBY

      expect(counts).to eq([2, 1, 1])
    end

    it "reuses results and merges shards of an application that uses rspec-rails" do
      with_rails_project do |directory|
        FileUtils.rm_r(File.join(directory, "test"))
        FileUtils.mkdir_p(File.join(directory, "spec/models"))
        File.write(File.join(directory, ".gitignore"), "/.ripr/\n/tmp/\n/log/\n*.sqlite3*\n")
        File.write(File.join(directory, "spec/rails_helper.rb"), <<~RUBY)
          require_relative "../config/environment"
          require "rspec/rails"

          RSpec.configure do |config|
            config.use_transactional_fixtures = true
            config.infer_spec_type_from_file_location!
            config.before(:suite) { Widget.where(label: "suite").first_or_create!(stock: 1) }
          end
        RUBY
        File.write(File.join(directory, "spec/models/widget_spec.rb"), <<~RUBY)
          require "rails_helper"

          RSpec.describe Widget do
            let!(:widget) { described_class.create!(label: "new", stock: 0) }

            it("reads the row of the suite") { expect(described_class.find_by!(label: "suite")).to be_stocked }
            it("rolls back the other rows") { expect(described_class.where(label: "new").map(&:stocked?)).to eq([false]) }
          end
        RUBY
        [%w[init -q], %w[add .], %w[-c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false commit -qm Initial]]
          .each { |arguments| expect(system("git", *arguments, chdir: directory)).to be(true) }

        environment = { "RAILS_ENV" => nil, "RACK_ENV" => nil, "DATABASE_URL" => nil, "PRIMARY_DATABASE_URL" => nil }
        run = lambda do |*arguments|
          output, error, status = Open3.capture3(environment, RbConfig.ruby, executable, *arguments, chdir: directory)
          expect(status.success?).to be(true), "#{output}\n#{error}"
          output
        end
        options = %w[--rails --framework rspec --jobs 1 --operators comparison app/models/widget.rb]
        first, second = Array.new(2) { run.call(*options) }
        score = first.lines.first
        expect(score).to match(/\AKilled [1-9]/)
        expect(second).to start_with(score).and match(/^Reused [1-9]\d* · Baseline 0 tests/)

        run.call("shard-plan", "2", *options)
        [1, 2].each { |index| run.call("--shard", "#{index}/2", "--report-dir", ".ripr/shard-#{index}", *options) }
        expect(run.call("merge", ".ripr/shard-1/shard.json", ".ripr/shard-2/shard.json")).to start_with(score)
      end
    end

    it "reuses a sharded baseline with a matching Rails SQLite snapshot" do
      counts, reports, original_database = run_fixture(<<~RUBY)
        require "json"
        require "open3"
        require "rbconfig"

        File.write(".gitignore", "/tmp/\n/log/\n/.ripr/\n")
        system("git", "init", "-q", exception: true)
        system("git", "-c", "maintenance.auto=false", "add", ".", exception: true)
        system("git", "-c", "maintenance.auto=false", "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test",
               "commit", "-qm", "fixture", exception: true)

        command = ->(args) do
          output, error, status = Open3.capture3(RbConfig.ruby, #{File.expand_path('../exe/ripr', __dir__).dump},
                                                *args, "--rails", "--operators", "comparison", "--jobs", "2")
          raise error unless status.success?

          output
        end
        command.call(%w[shard-plan 2])
        plan = JSON.parse(File.read(".ripr/shard-plan.json"))
        reports = (1..2).map do |index|
          JSON.parse(command.call(["--shard", "\#{index}/2", "--reporter", "agent"]))
        end
        puts JSON.generate([plan.dig("report", "run", "metrics", "baseline_tests_run"), reports, File.exist?("test.sqlite3")])
      RUBY

      expect(counts).to eq(1)
      expect(reports.map { |report| report.dig("run", "metrics", "baseline_tests_run") }).to eq([0, 0])
      expect(reports.sum { |report| report.dig("summary", "killed") }).to eq(1)
      expect(original_database).to be(false)
    end

    it "plans shards for tests that read assets through Propshaft and rejects a changed asset" do
      with_rails_project do |directory|
        File.write(File.join(directory, ".gitignore"), "/tmp/\n/log/\n/.ripr/\n/test.sqlite3*\n/app/assets/builds/\n")
        asset = File.join(File.realpath(directory), "app/assets/builds/app.css")
        FileUtils.mkdir_p(File.dirname(asset))
        File.write(asset, "ready")
        test = File.join(directory, "test/widget_test.rb")
        reader = "  def test_asset = assert_equal(5, Propshaft::Asset.new(Pathname(#{asset.dump}), " \
                 "logical_path: 'app.css', load_path: nil).length)"
        File.write(test, "module Propshaft; end\nrequire 'propshaft/asset'\n#{File.read(test).sub(/\nend\n\z/, "\n#{reader}\nend\n")}")
        [%w[init -q], %w[add .], %w[-c user.name=Test -c user.email=test@example.test commit -qm fixture]].each do |arguments|
          system("git", "-C", directory, *arguments, exception: true)
        end
        run = lambda do |*arguments|
          Open3.capture3(RbConfig.ruby, executable, *arguments, "--rails", "--operators", "comparison", "--jobs", "1", "--no-samples",
                         chdir: directory)
        end

        _, error, status = run.call("shard-plan", "2")
        expect(status.success?).to be(true), error
        plan = JSON.parse(File.read(File.join(directory, ".ripr/shard-plan.json")))
        expect(plan.dig("identity", "test_load_inputs")).to include(asset => match(/\A[0-9a-f]{64}\z/))
        expect(run.call("--shard", "1/2").last.exitstatus).to eq(0)

        File.write(asset, "other")
        _, error, status = run.call("--shard", "1/2")
        expect([status.exitstatus, error]).to match([1, include("shard plan")])
      end
    end

    it "selects Rails tests with a matching reach map and falls back when SQLite inputs change" do
      inputs, reports, diagnostics = run_fixture(<<~RUBY)
        require "fileutils"
        require "json"
        require "open3"
        require "rbconfig"
        require "sqlite3"

        template = "app/views/widgets/status.html.erb"
        FileUtils.mkdir_p(File.dirname(template))
        File.write(template, "ready")
        File.write(".gitignore", "/tmp/\\n/log/\\n/.ripr/\\n/test.sqlite3*\\n/\#{template}\\n")
        SQLite3::Database.new("test.sqlite3") { |database| database.execute("PRAGMA user_version = 1") }
        test = "test/widget_test.rb"
        reader = "  def test_template = assert_includes(ActionView::Template::Sources::File.new(\#{template.dump}).to_s, 'ready')"
        write_on_flag = "    File.write(\#{template.dump}, 'ready again') if File.file?('.ripr/change-template')"
        tests = File.read(test).sub("  def test_stocked\\n", "  def test_stocked\\n\#{write_on_flag}\\n")
        tests = tests.sub(/\\nend\\n\\z/, "\\n\#{reader}\\nend\\n")
        File.write(test, "require 'action_view/template/sources/file'\\n\#{tests}")
        system("git", "init", "-q", exception: true)
        system("git", "-c", "maintenance.auto=false", "add", ".", exception: true)
        system("git", "-c", "maintenance.auto=false", "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test",
               "commit", "-qm", "fixture", exception: true)

        command = ->(*args) do
          output, error, status = Open3.capture3(RbConfig.ruby, #{executable.dump},
                                                *args, "--rails", "--operators", "comparison", "--jobs", "1")
          raise error unless status.success?

          [output, error]
        end
        command.call("reach-map")
        map = JSON.parse(File.read(".ripr/reach-map.json"))
        source = "app/models/widget.rb"
        File.write(source, File.read(source).sub("stock >= MINIMUM_STOCK", "stock >= 1"))

        args = ["--since", "HEAD", "--reach-map", ".ripr/reach-map.json", "--reporter", "agent"]
        selected, = command.call(*args)

        File.write(template, "ready again")
        template_fallback, template_diagnostic = command.call(*args)
        File.write(template, "ready")

        flag = ".ripr/change-template"
        File.write(flag, "")
        execution_fallback, execution_diagnostic = command.call(*args)
        File.unlink(flag)
        File.write(template, "ready")

        SQLite3::Database.new("test.sqlite3") { |database| database.execute("CREATE TABLE seed_marker (id integer)") }
        database_fallback, database_diagnostic = command.call(*args)
        reports = [selected, template_fallback, execution_fallback, database_fallback].map { |report| JSON.parse(report) }
        diagnostics = [template_diagnostic, execution_diagnostic, database_diagnostic]
        puts JSON.generate([map.fetch("required_inputs").keys, reports, diagnostics])
      RUBY

      expect(inputs).to include("app/views/widgets/status.html.erb")
      expect(reports.map { |report| report.dig("run", "metrics", "baseline_tests_run") }).to eq([1, 2, 2, 2])
      expect(reports.first.dig("run", "metrics", "baseline_reach_map")).to be(true)
      expect(reports.map { |report| report.dig("summary", "killed") }).to eq([1, 1, 1, 1])
      expect(diagnostics.first).to include("reach-map fallback: required input files changed")
      expect(diagnostics[1]).to include("reach-map fallback: required input files changed during the selected baseline")
      expect(diagnostics.last).to include("reach-map fallback: Rails database inputs changed or are unknown")
    end

    it "prepares the result cache only if a reach run with an opaque Rails boot falls back" do
      with_rails_project do |directory|
        File.write(File.join(directory, ".gitignore"), "/tmp/\n/log/\n/.ripr/\n/test.sqlite3*\n")
        boot = File.join(directory, "config/environment.rb")
        File.open(boot, "a") { |file| file.puts("Time.now") }
        tests = File.join(directory, "test/widget_test.rb")
        File.write(tests, <<~RUBY)
          require_relative "../config/environment"
          require "rails/test_help"

          class WidgetTest < ActiveSupport::TestCase
            def test_stocked
              marker = ".ripr/reject-selected-baseline"
              if File.file?(marker)
                File.unlink(marker)
                flunk "reject this baseline attempt"
              end
              assert Widget.find_by!(label: "booted").stocked?
              assert Widget.new(stock: 1).stocked?
              refute Widget.new(stock: 0).stocked?
            end

            def test_unrelated = assert(true)
          end
        RUBY
        git = ->(*args) { system("git", "-c", "maintenance.auto=false", *args, chdir: directory, exception: true) }
        git.call("init", "-q")
        git.call("add", ".")
        git.call("-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture")

        FileUtils.mkdir_p(File.join(directory, ".ripr"))
        audit = File.join(File.realpath(directory), ".ripr/cache-audit.rb")
        File.write(audit, <<~RUBY)
          require "ripr/cli"
          require "ripr/engine/runner"

          module ResultCacheAudit
            def initialize(...)
              File.write(".ripr/cache-initializations", "created\\n", mode: "a")
              super
            end
          end
          Ripr::Engine::ResultCache.prepend(ResultCacheAudit)
        RUBY
        env = { "RUBYOPT" => "#{ENV.fetch('RUBYOPT', '')} -r#{audit}" }
        command = lambda do |*options|
          output, error, status = Open3.capture3(env, RbConfig.ruby, executable, *options, "--rails",
                                                 "--operators", "comparison", "--jobs", "1", chdir: directory)
          expect(status.success?).to be(true), "#{output}\n#{error}"
          [output, error]
        end
        command.call("reach-map")
        source = File.join(directory, "app/models/widget.rb")
        File.write(source, File.read(source).sub("stock >= MINIMUM_STOCK", "stock >= 1"))
        flags = %w[--since HEAD --reach-map .ripr/reach-map.json --reporter agent]

        output, diagnostic = command.call(*flags)
        selected = JSON.parse(output)
        expect(diagnostic).not_to include("reach-map fallback")
        expect(selected.dig("run", "metrics", "baseline_tests_run")).to eq(1)
        expect(selected.fetch("summary")).to include("killed" => 1)
        log = File.join(directory, ".ripr/cache-initializations")
        expect(File).not_to exist(log)

        File.write(File.join(directory, ".ripr/reject-selected-baseline"), "")
        output, diagnostic = command.call(*flags)
        fallback = JSON.parse(output)
        expect(diagnostic).to include("reach-map fallback: the selected baseline failed")
        expect(fallback.dig("run", "metrics", "baseline_tests_run")).to eq(2)
        expect(fallback.fetch("summary")).to eq(selected.fetch("summary"))
        expect(File.read(log)).to eq("created\n")
        expect(File).to exist(File.join(directory, ".ripr/snapshot.json"))
      end
    end

    it "narrows over unchanged gem templates and checks their bytes again on replay" do
      inputs, reports, diagnostics, shard, opaque = run_fixture(<<~RUBY)
        require "fileutils"
        require "json"
        require "open3"
        require "tmpdir"

        Dir.mktmpdir("ripr-gem-views") do |directory|
          directory = File.realpath(directory)
          outer_spec = File.join(directory, "specifications/ripr-view-bundle-1.0.gemspec")
          nested = File.join(directory, "gems/ripr-view-bundle-1.0/vendor/bundle")
          gemspec = File.join(nested, "specifications/ripr-test-views-1.0.gemspec")
          relative = "app/views/widgets/status.html.erb"
          template = File.join(nested, "gems/ripr-test-views-1.0", relative)
          initializer = <<~CODE
            outer = Gem::Specification.new("ripr-view-bundle", "1.0")
            outer.loaded_from = \#{outer_spec.dump}
            outer.activate
            spec = Gem::Specification.new("ripr-test-views", "1.0")
            spec.loaded_from = \#{gemspec.dump}
            spec.activate
          CODE
          FileUtils.mkdir_p("config/initializers")
          File.write("config/initializers/gem_views.rb", initializer)
          FileUtils.mkdir_p(File.dirname(template))
          File.write(template, "ready")
          File.write(".gitignore", "/tmp/\\n/log/\\n/.ripr/\\n/test.sqlite3*\\n")
          test = "test/widget_test.rb"
          reader = "  def test_gem_template = assert_includes(ActionView::Template::Sources::File.new(\#{template.dump}).to_s, 'ready')"
          tests = File.read(test).sub(/\\nend\\n\\z/, "\\n\#{reader}\\nend\\n")
          File.write(test, "require 'action_view/template/sources/file'\\n\#{tests}")
          system("git", "init", "-q", exception: true)
          system("git", "-c", "maintenance.auto=false", "add", ".", exception: true)
          system("git", "-c", "maintenance.auto=false", "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test",
                 "commit", "-qm", "fixture", exception: true)

          command = ->(*args, expected: 0) do
            output, error, status = Open3.capture3(RbConfig.ruby, #{executable.dump}, *args,
                                                   "--rails", "--operators", "comparison", "--jobs", "1")
            raise error unless status.exitstatus == expected

            [output, error]
          end
          command.call("reach-map")
          map = File.read(".ripr/reach-map.json")
          source = "app/models/widget.rb"
          original = File.read(source)
          File.write(source, original.sub("stock >= MINIMUM_STOCK", "stock >= 1"))
          args = %w[--since HEAD --reach-map .ripr/reach-map.json --reporter agent]
          selected, = command.call(*args)

          File.write(template, "ready again")
          changed, changed_diagnostic = command.call(*args)

          fallback = File.join(directory, "replacement.html.erb")
          File.write(fallback, "ready")
          File.unlink(template)
          File.symlink(fallback, template)
          redirected, redirected_diagnostic = command.call(*args)

          reports = [selected, changed, redirected].map { |output| JSON.parse(output) }
          diagnostics = [changed_diagnostic, redirected_diagnostic]
          File.write(source, original)
          File.unlink(template)
          File.write(template, "ready")
          command.call("shard-plan", "1")
          plan = JSON.parse(File.read(".ripr/shard-plan.json"))
          File.write(template, "ready again")
          _, shard_diagnostic = command.call("--shard", "1/1", expected: 1)
          shard = [plan.dig("identity", "test_load_inputs", template), shard_diagnostic]

          File.write(test, File.read(test).sub(template.dump, fallback.dump))
          system("git", "-c", "maintenance.auto=false", "add", test, exception: true)
          system("git", "-c", "maintenance.auto=false", "-c", "user.name=Ripr Test", "-c", "user.email=test@example.test",
                 "commit", "-qm", "external template", exception: true)
          command.call("reach-map")
          opaque = JSON.parse(File.read(".ripr/reach-map.json")).fetch("opaque_tests")
          puts JSON.generate([[JSON.parse(map)["gem_templates"], map.include?(directory)], reports, diagnostics, shard, opaque])
        end
      RUBY

      expect(reports.map { |report| report.dig("run", "metrics", "baseline_tests_run") }).to eq([1, 2, 2])
      expect(reports.map { |report| report.dig("summary", "killed") }).to eq([1, 1, 1])
      expect(diagnostics).to all(include("reach-map fallback: required input files changed"))
      expect(inputs).to match([{ "ripr-test-views:app/views/widgets/status.html.erb" => a_string_matching(/\A[0-9a-f]{64}\z/) }, false])
      expect(shard).to match([a_string_matching(/\A[0-9a-f]{64}\z/), a_string_including("dependencies loaded by the baseline")])
      expect(opaque).to eq(["WidgetTest#test_gem_template"])
    end

    it "omits only verified Active Storage upload checksum reads from a reduced baseline" do
      with_rails_project do |directory|
        File.write(File.join(directory, ".gitignore"), "/tmp/\n/log/\n/.ripr/\n/test.sqlite3*\n")
        File.write(File.join(directory, "test/storage_test.rb"), <<~'RUBY')
          require "minitest/autorun"
          require "active_storage"
          require "active_storage/service/disk_service"
          require "stringio"

          class StorageTest < Minitest::Test
            class AlternateInput < StringIO; end

            def test_memory_upload
              upload(StringIO.new("content"))
            end

            def test_unknown_upload_input
              upload(AlternateInput.new("content"))
            end

            def test_independent_read
              service = upload(StringIO.new("content"))
              assert_equal "content", service.download("sampleobject")
            end

            def test_changed_upload_bytes
              input = StringIO.new("content")
              service = disk_service
              service.instance_variable_set(:@upload_io, input)
              def service.instrument(...)
                @upload_io.string = "updated"
                super(...)
              end
              service.upload("sampleobject", input, checksum: OpenSSL::Digest::MD5.base64digest("updated"))
            end

            private

            def upload(io)
              service = disk_service
              checksum = OpenSSL::Digest::MD5.base64digest("content")
              service.upload("sampleobject", io, checksum: checksum)
              service
            end

            def disk_service
              root = File.join(Dir.pwd, "tmp/objects", "#{Process.pid}-#{name}")
              ActiveStorage::Service::DiskService.new(root: root)
            end
          end
        RUBY
        git = ->(*args) { system("git", "-c", "maintenance.auto=false", *args, chdir: directory, exception: true) }
        git.call("init", "-q")
        git.call("add", ".")
        git.call("-c", "user.name=Ripr Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture")

        command = lambda do |*options|
          output, error, status = Open3.capture3(RbConfig.ruby, executable, *options, "--rails", "--operators", "comparison",
                                                 "--jobs", "1", chdir: directory)
          expect(status.success?).to be(true), "#{output}\n#{error}"
          output
        end
        command.call("reach-map")
        artifact = JSON.parse(File.read(File.join(directory, ".ripr/reach-map.json")))
        expect(artifact.fetch("opaque_tests")).to contain_exactly(
          "StorageTest#test_unknown_upload_input", "StorageTest#test_independent_read", "StorageTest#test_changed_upload_bytes"
        )

        source = File.join(directory, "app/models/widget.rb")
        File.write(source, File.read(source).sub("stock >= MINIMUM_STOCK", "stock >= 1"))
        selection = JSON.parse(command.call("--since", "HEAD", "--reach-map", ".ripr/reach-map.json", "--reporter", "agent"))
        full = JSON.parse(command.call("--since", "HEAD", "--reporter", "agent"))
        expect(selection.dig("run", "metrics", "baseline_tests_run")).to eq(4)
        expect(full.dig("run", "metrics", "baseline_tests_run")).to eq(5)
        expect(selection.fetch("summary")).to eq(full.fetch("summary"))
        expect(full.fetch("summary")).to include("killed" => 1)
      end
    end

    if (postgresql_url = ENV.fetch("RIPR_TEST_POSTGRESQL", nil))
      it "plans and runs shards with PostgreSQL" do
        with_rails_project do |directory|
          File.write(File.join(directory, ".gitignore"), "/tmp/\n/log/\n/.ripr/\n")
          [%w[init -q], %w[add .], %w[-c user.name=Test -c user.email=test@example.test commit -qm fixture]].each do |arguments|
            system("git", "-C", directory, *arguments, exception: true)
          end
          [%w[shard-plan 2], %w[--shard 1/2], %w[--shard 2/2]].each do |arguments|
            _, error, status = Open3.capture3({ "RIPR_TEST_DATABASE_URL" => postgresql_url }, RbConfig.ruby, executable, *arguments,
                                              "--rails", "--operators", "comparison", "--jobs", "1", "--no-samples", chdir: directory)
            expect(status.success?).to be(true), error
          end
        end
      end

      it "reuses results for an equal PostgreSQL database and compares its data and extensions" do
        require "pg"
        require "securerandom"

        name = "ripr_reuse_#{SecureRandom.hex(8)}_test"
        url = postgresql_url.sub(%r{/[^/]+\z}, "/#{name}")
        PG.connect(postgresql_url) do |admin|
          with_rails_project do |directory|
            reused = lambda do |time, statement = nil|
              admin.exec("DROP DATABASE IF EXISTS #{name}")
              admin.exec("CREATE DATABASE #{name}")
              PG.connect(url) do |session|
                session.exec("CREATE TABLE ar_internal_metadata (key varchar PRIMARY KEY, value varchar, " \
                             "created_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL)")
                session.exec_params("INSERT INTO ar_internal_metadata VALUES ('environment', 'test', $1, $1)", [time])
                session.exec(statement) if statement
              end
              cache_snapshot(directory, url: url).fetch("metrics").fetch("reused")
            end

            # The first run also fills the Bootsnap cache.
            expect(reused.call("2026-01-01")).to eq(0)
            expect(reused.call("2026-01-02")).to eq(1)
            ["UPDATE ar_internal_metadata SET value = 'other'", "CREATE EXTENSION citext"].each do |change|
              expect(reused.call("2026-01-03", change)).to eq(0)
              reused.call("2026-01-03")
            end
          end
        ensure
          admin.exec("DROP DATABASE IF EXISTS #{name}")
        end
      end

      it "clones disconnected PostgreSQL snapshots and falls back to the same captured data" do
        results = run_fixture(<<~'RUBY', url: postgresql_url)
          require "json"
          require "pg"
          require "ripr/integration/rails_database"
          require "tmpdir"

          source = "ripr_snapshot_#{SecureRandom.hex(8)}_test"
          admin = PG.connect(ENV.fetch("RIPR_TEST_DATABASE_URL"))
          connection = admin.conninfo_hash.reject { |_, value| value.nil? || value.empty? }
          connect = ->(name, &block) { PG.connect(connection.merge(dbname: name), &block) }
          config = { database: source, host: connection[:host], port: connection[:port], username: connection[:user],
                     password: connection[:password], sslmode: connection[:sslmode] }
          rows = ->(session) { session.exec("SELECT label FROM widgets ORDER BY label").column_values(0) }
          implementation = Ripr::Integration::RailsDatabase::PostgreSQL
          with_late_write = Class.new(implementation) do
            define_method(:dump) do |name, output|
              super(name, output)
              if output.end_with?("-ready")
                connect.call(parent) { |session| session.exec("INSERT INTO widgets (label) VALUES ('during capture')") }
              end
            end
          end
          begin
            admin.exec("CREATE DATABASE #{admin.quote_ident(source)}")
            connect.call(source) do |original|
              original.exec("CREATE TABLE widgets (id bigserial PRIMARY KEY, label text NOT NULL)")
              original.exec("INSERT INTO widgets (label) VALUES ('original')")
            end

            prefixes = []
            samples = [false, true].map.with_index do |connected, index|
              Dir.mktmpdir do |directory|
                database = (connected ? implementation : with_late_write).new(config, Dir.pwd, directory, index)
                prefix = database.parent.delete_suffix("parent")
                prefixes << prefix
                parent = connect.call(database.parent)
                parent.exec("INSERT INTO widgets (label) VALUES ('booted')")
                parent.exec("ANALYZE widgets")
                parent.close unless connected
                database.capture

                parent = connect.call(database.parent) unless connected
                parent.exec("INSERT INTO widgets (label) VALUES ('after capture')")
                parent.close
                worker = database.worker(0, fresh_boot: false)
                copied = connect.call(worker) do |session|
                  statistics = session.exec("SELECT 1 FROM pg_stats WHERE tablename = 'widgets'")
                  [rows.call(session), statistics.ntuples.positive?]
                end
                unless connected
                  template = admin.exec_params("SELECT datname FROM pg_database WHERE starts_with(datname, $1) AND NOT datallowconn", [prefix])
                  admin.exec("DROP DATABASE #{admin.quote_ident(template[0].fetch('datname'))}")
                end
                fallback = connect.call(database.worker(0, fresh_boot: false), &rows)
                pristine = database.worker(0, fresh_boot: true)
                [*copied, fallback, connect.call(pristine, &rows)]
              ensure
                parent&.close unless parent&.finished?
                database&.close
              end
            end
            leaked = admin.exec("SELECT datname FROM pg_database").column_values(0).select do |name|
              prefixes.any? { |prefix| name.start_with?(prefix) }
            end
            puts JSON.generate([samples, connect.call(source, &rows), leaked])
          ensure
            admin.exec("DROP DATABASE IF EXISTS #{admin.quote_ident(source)}")
            admin.close
          end
        RUBY

        expect(results).to eq([[[%w[booted original], true, %w[booted original], ["original"]],
                                [%w[booted original], false, %w[booted original], ["original"]]], ["original"], []])
      end

      it "reuses a sealed PostgreSQL template only for equivalent booted database content" do
        restore_help, = Open3.capture2("pg_restore", "--help")
        skip "pg_restore has no stable restrict key option" unless restore_help.include?("--restrict-key")

        copies, original, materialized, unlogged, concurrent, ambiguous, collision = run_fixture(<<~'RUBY', url: postgresql_url)
          require "digest"
          require "json"
          require "pg"
          require "ripr/integration/rails_database"
          require "tmpdir"

          ENV["RIPR_POSTGRESQL_TEMPLATE_CACHE"] = "1"
          source = "ripr_snapshot_#{SecureRandom.hex(8)}_test"
          admin = PG.connect(ENV.fetch("RIPR_TEST_DATABASE_URL"))
          connection = admin.conninfo_hash.reject { |_, value| value.nil? || value.empty? }
          connect = ->(name, &block) { PG.connect(connection.merge(dbname: name), &block) }
          config = { database: source, host: connection[:host], port: connection[:port], username: connection[:user],
                     password: connection[:password], sslmode: connection[:sslmode] }
          role = admin.exec("SELECT current_user").getvalue(0, 0)
          scope = Digest::SHA256.hexdigest([Dir.pwd, source, 0, role].join("\0")).slice(0, 32)
          slot = "ripr_test_cache_#{scope}"
          template = lambda do
            admin.exec_params(<<~SQL, [slot]).first
              SELECT oid, datallowconn, shobj_description(oid, 'pg_database') AS marker
                FROM pg_database
               WHERE datname = $1
            SQL
          end
          raise "test cache slot already exists" if template.call
          own_slot = true
          rows = ->(session) { session.exec("SELECT label FROM widgets ORDER BY id").column_values(0) }
          analyzed = ->(session) { session.exec("SELECT 1 FROM pg_stats WHERE tablename = 'widgets'").ntuples.positive? }
          implementation = Ripr::Integration::RailsDatabase::PostgreSQL

          begin
            admin.exec("CREATE DATABASE #{admin.quote_ident(source)}")
            own_source = true
            connect.call(source) do |session|
              session.exec("CREATE TABLE widgets (id bigserial PRIMARY KEY, label text NOT NULL)")
              session.exec("INSERT INTO widgets (label) VALUES ('original')")
            end

            capture = lambda do |label, advance: false, schema: false, view: nil, unlogged: false, idle_timeout: nil, &observe|
              Dir.mktmpdir do |directory|
                database = implementation.new(config, Dir.pwd, directory, 0)
                connect.call(database.parent) do |session|
                  session.exec_params("INSERT INTO widgets (id, label) VALUES (2, $1)", [label])
                  session.exec("SELECT setval('widgets_id_seq', 10)") if advance
                  session.exec("ALTER TABLE widgets ADD COLUMN stock integer") if schema
                  session.exec("ALTER TABLE widgets SET UNLOGGED") if unlogged
                  if view
                    session.exec_params("SELECT set_config('ripr.fixture_value', $1, false)", [view])
                    session.exec("CREATE MATERIALIZED VIEW capture_value AS SELECT current_setting('ripr.fixture_value', true) AS value")
                  end
                  session.exec("ANALYZE widgets")
                end
                previous_options = ENV["PGOPTIONS"]
                begin
                  ENV["PGOPTIONS"] = "#{previous_options} -c idle_session_timeout=#{idle_timeout}" if idle_timeout
                  database.capture
                ensure
                  ENV["PGOPTIONS"] = previous_options
                end
                observe.call(database)
              ensure
                database&.close
              end
            end

            samples = 5.times.map do |run|
              capture.call(run >= 2 ? "changed" : "booted", advance: run >= 3, schema: run >= 4) do |database|
                ready = connect.call(database.worker(0, fresh_boot: false)) do |worker|
                  state = [rows.call(worker), worker.exec("SELECT last_value FROM widgets_id_seq").getvalue(0, 0),
                           worker.exec("SELECT * FROM widgets LIMIT 0").fields, analyzed.call(worker)]
                  worker.exec("INSERT INTO widgets (id, label) VALUES (99, 'written by worker')")
                  state
                end
                local = database.parent.delete_suffix("parent") + "template"
                local_template = admin.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [local]).ntuples.positive?
                [template.call, ready, connect.call(database.worker(0, fresh_boot: true), &rows), local_template]
              end
            end

            previous = template.call
            materialized = %w[first second].map do |view|
              capture.call("changed", advance: true, schema: true, view: view) do |database|
                actual = connect.call(database.worker(0, fresh_boot: false)) do |worker|
                  worker.exec("SELECT value FROM capture_value").getvalue(0, 0)
                end
                [actual, template.call == previous]
              end
            end
            unlogged = capture.call("unlogged", unlogged: true) do |database|
              [connect.call(database.worker(0, fresh_boot: false), &rows), template.call == previous]
            end

            idle_timeout = 200 if admin.server_version >= 140_000
            scenarios = idle_timeout ? %i[idle terminated] : [:idle]
            concurrent = scenarios.to_h do |scenario|
              result = capture.call("older run", idle_timeout: idle_timeout) do |older|
                previous = template.call
                if scenario == :terminated
                  lease = older.instance_variable_get(:@cache_lease)
                  terminated = admin.exec_params("SELECT pg_terminate_backend($1, 5000)", [lease.backend_pid]).getvalue(0, 0)
                  raise "could not terminate test lease" unless terminated == "t"
                elsif idle_timeout
                  sleep 0.45
                end
                capture.call("newer run") do |newer|
                  workers = [older, newer].map do |database|
                    connect.call(database.worker(0, fresh_boot: false)) { |worker| [rows.call(worker), analyzed.call(worker)] }
                  end
                  [template.call == previous, workers]
                end
              end
              [scenario, result]
            end

            missed_acknowledgement = true
            Ripr::Integration::RailsDatabase::PostgreSQLTemplateCache.prepend(Module.new do
              define_method(:downgrade_lock) do
                if missed_acknowledgement
                  missed_acknowledgement = false
                  raise PG::Error, "simulated lost publication acknowledgement"
                end
                super()
              end
            end)
            previous = template.call
            ambiguous = capture.call("published during connection loss") do |database|
              state = connect.call(database.worker(0, fresh_boot: false)) { |worker| [rows.call(worker), analyzed.call(worker)] }
              [!missed_acknowledgement && template.call != previous, state]
            end

            unrelated = "managed separately"
            admin.exec("COMMENT ON DATABASE #{admin.quote_ident(slot)} IS #{admin.escape_literal(unrelated)}")
            previous = template.call
            collision = capture.call("separate database") do |database|
              [connect.call(database.worker(0, fresh_boot: false), &rows), template.call == previous]
            end

            puts JSON.generate([samples, connect.call(source, &rows), materialized, unlogged, concurrent, ambiguous, collision])
          ensure
            admin.exec("DROP DATABASE IF EXISTS #{admin.quote_ident(slot)}") if own_slot
            admin.exec("DROP DATABASE IF EXISTS #{admin.quote_ident(source)}") if own_source
            admin.close
          end
        RUBY

        templates = copies.map(&:first)
        expect(templates).to all(include("datallowconn" => "f"))
        expect(templates[0]).to eq(templates[1])
        expect(templates.map { |template| template.fetch("oid") }.uniq.size).to eq(4)
        expect(copies.map { |_, ready, _, _| ready }).to eq(
          [[%w[original booted], "1", %w[id label], true], [%w[original booted], "1", %w[id label], true],
           [%w[original changed], "1", %w[id label], true], [%w[original changed], "10", %w[id label], true],
           [%w[original changed], "10", %w[id label stock], true]]
        )
        expect(copies.map { |_, _, pristine, _| pristine }).to eq([["original"]] * 5)
        expect(copies[1].last).to be(false)
        expect(original).to eq(["original"])
        expect(materialized).to eq([["first", true], ["second", true]])
        expect(unlogged).to eq([%w[original unlogged], true])
        workers = [[["original", "older run"], true], [["original", "newer run"], true]]
        expect(concurrent.fetch("idle")).to eq([true, workers])
        expect(concurrent.fetch("terminated")).to eq([false, workers]) if concurrent.key?("terminated")
        expect(ambiguous).to eq([true, [["original", "published during connection loss"], true]])
        expect(collision).to eq([["original", "separate database"], true])
      end
    end

    %w[sqlite postgresql mysql].each do |adapter|
      url = ENV.fetch("RIPR_TEST_#{adapter.upcase}", nil)
      next unless adapter == "sqlite" || url

      it "isolates Rails #{adapter} trials and supports a fresh boot with Bootsnap, Zeitwerk, and Spring installed" do
        result = run_fixture(<<~'RUBY', url: url)
          require "json"
          require "open3"
          require "rbconfig"
          require "ripr/integration/rails"

          # A zero-byte source also catches accidental initializers writing into the original SQLite DB.
          File.write("test.sqlite3", "") unless ENV["RIPR_TEST_DATABASE_URL"]
          rails = Ripr::Integration::Rails.new
          rails.prepare
          rails.boot
          raise "Zeitwerk failed to load Widget" unless Widget.find_by!(label: "booted").stocked?
          raise "Bootsnap was not loaded" unless defined?(Bootsnap)
          raise "Spring binstub was not loaded" unless $LOADED_FEATURES.any? { |path| path.end_with?("spring/binstub.rb") }
          raise "Spring was not bypassed" unless ENV["DISABLE_SPRING"] == "1"
          parent_database = ActiveRecord::Base.connection_db_config.database
          Widget.create!(label: "before fork", stock: 1)
          rails.prepare_workers(2)
          snapshots = rails.cache_snapshot_paths
          cacheable_database = snapshots && snapshots.size == 2 && snapshots.all? { |path| File.file?(path) }

          workers = [0, 1].map do |slot|
            fork do
              rails.with_worker(slot) do
                before = Widget.count
                Widget.create!(label: "child mutation", stock: 1)
                File.write("worker-#{slot}.json", JSON.generate([ActiveRecord::Base.connection_db_config.database, before, Widget.count]))
              end
              exit! 0
            end
          end
          workers.each do |worker|
            Process.wait(worker)
            raise "worker failed" unless $?.success?
          end

          child = fork do
            rails.with_worker(0, fresh_boot: true) do
              script = <<~FRESH
                require "ripr/integration/rails"
                fresh = Ripr::Integration::Rails.new
                fresh.prepare
                fresh.boot
                puts JSON.generate([ActiveRecord::Base.connection_db_config.database, Widget.count])
                fresh.close
              FRESH
              output, error, status = Open3.capture3(RbConfig.ruby, "-I", File.dirname($LOADED_FEATURES.grep(/ripr\/integration\/rails\.rb/).first, 3), "-e", script)
              raise error unless status.success?
              File.write("fresh.json", output)
            end
            exit! 0
          end
          Process.wait(child)
          raise "fresh boot failed" unless $?.success?

          rails.close
          source_unchanged = !File.exist?("test.sqlite3") || File.size("test.sqlite3").zero?
          puts JSON.generate([parent_database, *[0, 1].map { |slot| JSON.parse(File.read("worker-#{slot}.json")) },
                              JSON.parse(File.read("fresh.json")), source_unchanged, ENV["DISABLE_SPRING"], cacheable_database])
        RUBY

        parent, first, second, fresh, source_unchanged, spring, cacheable_database = result
        expect([parent, first.first, second.first].uniq.size).to eq(3)
        expect(first.drop(1)).to eq([2, 3])
        expect(second.drop(1)).to eq([2, 3])
        expect(fresh).to eq([first.first, 1])
        expect(source_unchanged).to be(true)
        expect(spring).to eq("0")
        expect(cacheable_database).to eq(adapter == "mysql" ? nil : true)
      end
    end
  end
end
