# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "tempfile"

module Ripr
  class Snapshot
    VERSION = 6
    # Shells, terminals, coding agents, and CI set these to new values for each session, run, or host. The composite action passes
    # its inputs to ripr in RIPR_ACTION_*.
    SESSION_VARIABLES = /\A(?:
      _ | OLDPWD | SHLVL | SECURITYSESSIONID | LaunchInstanceID | SSH_(?:AGENT_PID|AUTH_SOCK|CLIENT|CONNECTION|TTY) |
      TMUX | STY | WINDOW(?:ID)? | \w+_PANE | \w+_(?:PANE|SURFACE|TAB|WINDOW)_ID | (?:TERM|ITERM|XDG)_SESSION_ID | HERDR_WORKSPACE_ID |
      VSCODE_\w+ | GNOME_TERMINAL_\w+ | KONSOLE_DBUS_\w+ | KITTY_(?:PID|LISTEN_ON) | ALACRITTY_(?:LOG|SOCKET) | WEZTERM_UNIX_SOCKET |
      ZELLIJ_SESSION_NAME | WT_SESSION | NVIM | GPG_TTY | DESKTOP_STARTUP_ID | STARSHIP_SESSION_KEY | ATUIN_SESSION |
      CLAUDE_(?:CODE_\w+|PID|EFFORT) | CLAUDECODE | AI_AGENT | GIT_EDITOR | NoDefaultCurrentDirectoryInExePath |
      GITHUB_(?!(?:ACTIONS|WORKSPACE)\z)\w+ | ACTIONS_\w+ | RUNNER_(?:NAME|TRACKING_ID) | HCA_CLOUD_PROVIDER | SGX_AESM_ADDR |
      INVOCATION_ID | JOURNAL_STREAM | SYSTEMD_EXEC_PID | HOSTNAME |
      CIRCLE_\w+ | BASH_ENV | BUILDKITE_\w+ | TRAVIS_\w+ |
      CI_(?:JOB|PIPELINE|COMMIT|RUNNER|CONCURRENT|NODE|MERGE_REQUEST|EXTERNAL_PULL_REQUEST|UPSTREAM|TRIGGER)_\w+ |
      CI_(?:OPEN_MERGE_REQUESTS|REPOSITORY_URL|REGISTRY_PASSWORD|DEPENDENCY_PROXY_PASSWORD|TRACEPARENT|TRACESTATE) | GITLAB_USER_\w+ |
      BUILD_(?:ID|NUMBER|TAG|URL|DISPLAY_NAME) | EXECUTOR_NUMBER | GIT_(?:PREVIOUS_(?:SUCCESSFUL_)?)?COMMIT |
      RIPR_ACTION_\w+
    )\z/x
    private_constant :SESSION_VARIABLES

    # Mutations of one method have the same long lists of tests. The file has each list and each test once.
    module SharedLists
      HASH_FIELDS = %w[tests dependency_hashes].freeze
      RECORD_FIELDS = ["covering_tests", *HASH_FIELDS].freeze
      PROBE_FIELDS = %w[reach infect].freeze

      module_function

      def pack(data)
        items = {}
        lists = {}
        known = {}.compare_by_identity
        packed = replace(data) do |list|
          known[list] ||= lists[list.map { |item| items[item] ||= items.size }] ||= lists.size
        end
        packed.merge("items" => items.keys, "lists" => lists.keys)
      end

      def unpack(data)
        items = data.fetch("items", [])
        lists = data.fetch("lists", []).map { |list| list.map { |index| items.fetch(index) }.freeze }
        hashes = {}
        replace(data.except("items", "lists")) do |index, field|
          next index unless index.is_a?(Integer)

          HASH_FIELDS.include?(field) ? hashes[index] ||= lists.fetch(index).to_h.freeze : lists.fetch(index)
        end
      end

      def replace(data)
        records = data.fetch("mutants").transform_values do |record|
          record.merge(record.slice(*RECORD_FIELDS).to_h { |field, value| [field, value && yield(value, field)] })
        end
        return data.merge("mutants" => records) unless (probe = data.dig("baseline", "probe"))

        sites = probe.slice(*PROBE_FIELDS).to_h { |field, tests| [field, tests.transform_values { |list| yield(list, field) }] }
        data.merge("mutants" => records, "baseline" => data["baseline"].merge("probe" => probe.merge(sites)))
      end
    end
    private_constant :SharedLists

    class << self
      # Name patterns of the variables that the project declares to have no effect on its tests.
      attr_writer :ignored_variables
    end

    def self.environment_hash(root: Dir.pwd)
      Digest::SHA256.hexdigest(Marshal.dump(environment(root).sort))
    end

    # Names the variables that change between runs. The digests are too short to find the value of a secret.
    def self.environment_digests(root: Dir.pwd)
      environment(root).to_h do |name, value|
        [name.dup.force_encoding(Encoding::UTF_8).scrub, Digest::SHA256.hexdigest(value)[0, 4]]
      end
    end

    # Paths in the project count relative to it, so that the values are the same in each worktree.
    def self.environment(root)
      roots = [root, ENV.fetch("PWD", root)].uniq.select { |path| File.identical?(path, root) }.map { |path| Regexp.escape(path.b) }
      in_project = Regexp.new("(?:#{roots.join('|')})(?=[/:]|\\z)".b, Regexp::NOENCODING)
      variables = ENV.reject do |name, _value|
        SESSION_VARIABLES.match?(name) || @ignored_variables&.any? { |pattern| File.fnmatch?(pattern, name) }
      end
      variables.transform_values { |value| value.b.gsub(in_project, ".") }
    end
    private_class_method :environment

    def self.feature_fingerprint(path, root: Dir.pwd, resolved: File.realpath(path), content_digest: nil)
      target = resolved.delete_prefix("#{File.realpath(root)}/")
      checksum = content_digest || Digest::SHA256.file(resolved).hexdigest
      Digest::SHA256.hexdigest("#{target}\0#{checksum}")
    end

    PATH = ".ripr/snapshot.json"
    MAX_SCOPES = 8

    # A scope identifies the selected files, tests, and settings. The path always has the results of the last run, and a directory
    # next to it keeps the last results of each scope, so that a run with another scope does not lose them.
    def initialize(path = PATH, scope: nil)
      @path = File.expand_path(path)
      @scope = scope
      @scope_path = File.join(File.dirname(@path), "scopes", "#{scope}.json") if scope
    end

    def read
      data = read_file(@path)
      other_scope = @scope && data.key?("scope") && data["scope"] != @scope
      other_scope && File.file?(@scope_path) ? read_file(@scope_path) : data
    end

    def write(data)
      write_file(@scope ? { "scope" => @scope }.merge(data) : data)
      keep_scope if @scope
    end

    private

    # The two names share one file until the next run replaces the first name.
    def keep_scope
      directory = File.dirname(@scope_path)
      FileUtils.mkdir_p(directory)
      FileUtils.rm_f(@scope_path)
      begin
        File.link(@path, @scope_path)
      rescue SystemCallError, NotImplementedError
        FileUtils.cp(@path, @scope_path)
      end
      others = Dir.glob(File.join(directory, "*.json")) - [@scope_path]
      FileUtils.rm_f(others.sort_by { |path| File.mtime(path) }.reverse.drop(MAX_SCOPES - 1))
    rescue SystemCallError => e
      warn "ripr: cannot keep the results of this scope: #{e.message}"
    end

    def read_file(path)
      return {} unless File.file?(path)

      data = JSON.parse(File.read(path), freeze: true)
      unless data.is_a?(Hash) && data["version"] == VERSION && data["mutants"].is_a?(Hash) && data["mutants"].values.all?(Hash)
        warn "ripr: ignoring unsupported snapshot #{path}"
        return {}
      end
      SharedLists.unpack(data)
    rescue JSON::ParserError, IndexError, TypeError, NoMethodError
      warn "ripr: ignoring corrupt snapshot #{path}"
      {}
    end

    def write_file(data)
      directory = File.dirname(@path)
      FileUtils.mkdir_p(directory)
      Tempfile.create(["snapshot-", ".json"], directory) do |file|
        file.write(JSON.generate(data.key?("mutants") ? SharedLists.pack(data) : data))
        file.flush
        file.fsync
        file.close
        File.rename(file.path, @path)
      end
    end
  end
end
