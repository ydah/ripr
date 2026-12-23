# frozen_string_literal: true

require "rbconfig"
require_relative "git"

module Ripr
  # Runs ripr in a new process after each change, so that no loaded code carries over.
  class Watch
    EXECUTABLE = File.expand_path("../../exe/ripr", __dir__)
    INTERVAL = 0.5

    def initialize(arguments, config, directory:, stderr:)
      @config = config
      @stderr = stderr
      @directory = directory
      @git = Git.new
      @command = [RbConfig.ruby, EXECUTABLE, *default_selection, *arguments]
    end

    def run
      previous = trap("INT") { @stopped = true }
      until @stopped
        seen = files
        Process.wait(Process.spawn(*@command, chdir: @directory))
        @stderr.puts "ripr: watching for changes, press Ctrl-C to stop" unless @stopped
        wait_for_change(seen)
      end
      130
    ensure
      trap("INT", previous)
    end

    private

    def default_selection
      return [] if @config[:full] || !@config[:only].empty?

      @git.merge_base(@config[:since] || "HEAD")
      [*(%w[--since HEAD] unless @config[:since]), "--include-tests-diff"]
    rescue Error
      raise if @config[:since]

      []
    end

    def wait_for_change(seen)
      current = seen
      until @stopped
        sleep INTERVAL
        latest = files
        return if latest != seen && latest == current

        current = latest
      end
    end

    def files
      paths = begin
        @git.files
      rescue Error
        Dir.glob("**/*").select { |path| File.file?(path) }
      end
      ignored = [".ripr/", "#{@config[:report_dir].delete_suffix('/')}/"]
      paths.reject { |path| path.start_with?(*ignored) }.to_h { |path| [path, signature(path)] }
    end

    def signature(path)
      stat = File.stat(path)
      [stat.mtime, stat.size, stat.ino]
    rescue SystemCallError
      nil
    end
  end
end
