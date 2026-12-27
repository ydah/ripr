# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "tempfile"

module Ripr
  class Snapshot
    VERSION = 5
    # Shells, terminals, coding agents, and CI set these to new values for each session, run, or host. The composite action passes
    # its inputs to ripr in RIPR_ACTION_*.
    SESSION_VARIABLES = /\A(?:
      _ | OLDPWD | SHLVL | SECURITYSESSIONID | LaunchInstanceID | SSH_(?:AUTH_SOCK|CLIENT|CONNECTION|TTY) |
      TMUX | STY | WINDOW(?:ID)? | \w+_PANE | \w+_(?:PANE|SURFACE|TAB|WINDOW)_ID | (?:TERM|ITERM)_SESSION_ID | HERDR_WORKSPACE_ID |
      CLAUDE_(?:CODE_\w+|PID|EFFORT) |
      GITHUB_(?!(?:ACTIONS|WORKSPACE)\z)\w+ | ACTIONS_\w+ | RUNNER_(?:NAME|TRACKING_ID) | HCA_CLOUD_PROVIDER | SGX_AESM_ADDR |
      INVOCATION_ID | JOURNAL_STREAM | SYSTEMD_EXEC_PID | HOSTNAME |
      CIRCLE_\w+ | BASH_ENV | BUILDKITE_\w+ | TRAVIS_\w+ |
      CI_(?:JOB|PIPELINE|COMMIT|RUNNER|CONCURRENT|NODE|MERGE_REQUEST|EXTERNAL_PULL_REQUEST|UPSTREAM|TRIGGER)_\w+ |
      CI_(?:OPEN_MERGE_REQUESTS|REPOSITORY_URL|REGISTRY_PASSWORD|DEPENDENCY_PROXY_PASSWORD|TRACEPARENT|TRACESTATE) | GITLAB_USER_\w+ |
      BUILD_(?:ID|NUMBER|TAG|URL|DISPLAY_NAME) | EXECUTOR_NUMBER | GIT_(?:PREVIOUS_(?:SUCCESSFUL_)?)?COMMIT |
      RIPR_ACTION_\w+
    )\z/x
    private_constant :SESSION_VARIABLES

    def self.environment_hash
      Digest::SHA256.hexdigest(Marshal.dump(ENV.reject { |name, _value| SESSION_VARIABLES.match?(name) }.sort))
    end

    def self.feature_fingerprint(path, root: Dir.pwd, resolved: File.realpath(path), content_digest: nil)
      target = resolved.delete_prefix("#{File.realpath(root)}/")
      checksum = content_digest || Digest::SHA256.file(resolved).hexdigest
      Digest::SHA256.hexdigest("#{target}\0#{checksum}")
    end

    def initialize(path = ".ripr/snapshot.json")
      @path = File.expand_path(path)
    end

    def read
      return {} unless File.file?(@path)

      data = JSON.parse(File.read(@path), freeze: true)
      unless data.is_a?(Hash) && data["version"] == VERSION && data["mutants"].is_a?(Hash) && data["mutants"].values.all?(Hash)
        warn "ripr: ignoring unsupported snapshot #{@path}"
        return {}
      end
      data
    rescue JSON::ParserError
      warn "ripr: ignoring corrupt snapshot #{@path}"
      {}
    end

    def write(data)
      directory = File.dirname(@path)
      FileUtils.mkdir_p(directory)
      Tempfile.create(["snapshot-", ".json"], directory) do |file|
        file.write(JSON.generate(data))
        file.flush
        file.fsync
        file.close
        File.rename(file.path, @path)
      end
    end
  end
end
