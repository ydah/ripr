# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "tmpdir"
require_relative "worker_memory"

module Ripr
  module Engine
    module Child
      MEMORY_CHECK_SECONDS = 0.5
      MINIMUM_CPU_SECONDS = 60
      STOP_SIGNALS = Signal.list.values_at("INT", "TERM").freeze
      private_constant :MEMORY_CHECK_SECONDS, :MINIMUM_CPU_SECONDS, :STOP_SIGNALS

      def self.call(timeout_ms:, &block)
        batch([nil], jobs: 1, timeout: ->(_) { timeout_ms }) { block.call }.first.last
      end

      # Yields each group in its own process and returns the results in order. The parent repeats the work of a process that failed.
      def self.map(groups)
        workers = groups.map do |group|
          reader, writer = IO.pipe(binmode: true)
          pid = fork do
            reader.close
            writer.write(Marshal.dump(yield(group)))
            writer.close
          ensure
            exit!
          end
          writer.close
          [pid, reader]
        end
        dumps = workers.map { |_pid, reader| reader.read }
        workers = workers.each { |pid, reader| [reader.close, Process.waitpid(pid)] }.clear
        groups.zip(dumps).map { |group, dump| dump.empty? ? yield(group) : Marshal.load(dump) } # rubocop:disable Security/MarshalLoad -- Only our own process wrote it.
      ensure
        workers&.each do |pid, reader|
          reader.close
          Process.kill("KILL", pid)
          Process.waitpid(pid)
        rescue SystemCallError
          nil
        end
      end

      def self.batch(tasks, jobs:, timeout:, slot_for: nil, stop: nil, skip: nil, report_ms: 0, memory: nil, on_complete: nil,
                     on_result: nil, &)
        pending = tasks.dup
        active = {}
        completed = []
        slots = (0...(slot_for ? jobs : [jobs, tasks.length].min)).to_a.reverse
        on_complete&.call(0, tasks.length)
        until pending.empty? && active.empty?
          break if stop&.call

          while active.length < jobs && (index = pending.index { |task| slot_for.nil? || slots.include?(slot_for.call(task)) })
            task = pending.delete_at(index)
            slot = slot_for ? slots.delete(slot_for.call(task)) : slots.pop
            started = monotonic if on_result
            state = spawn_child(task, timeout.call(task), slot, &)
            state[:started] = started if on_result
            state[:check_memory_at] = monotonic + MEMORY_CHECK_SECONDS if memory
            active[state.fetch(:reader)] = state
          end
          check_memory(active.each_value, memory) if memory
          ready = IO.select(active.keys, nil, nil, 0.01)&.first || []
          ready.each { |reader| drain(active.fetch(reader)) }
          active.each_value.to_a.each do |state|
            state[:wait_status] ||= Process.waitpid2(state.fetch(:pid), Process::WNOHANG)&.last
            expired = state[:oversized] || monotonic >= state.fetch(:deadline)
            next unless expired || state[:wait_status]
            next if !state[:wait_status] && !state[:oversized] && report_ms.positive? && request_report(state, report_ms)

            drain(state) if state[:wait_status] && !state[:eof]
            payload = if state[:wait_status] then decode(state.fetch(:buffer)).merge(stop_signal(state[:wait_status]))
                      elsif state[:oversized] then { "status" => "timeout", "oversized" => true }
                      else { "status" => "timeout" }
                      end
            stop(state)
            Process.waitpid(state.fetch(:pid)) unless state[:wait_status]
            remove_directory(state)
            completed << [state.fetch(:task), payload]
            active.delete(state.fetch(:reader))
            state.fetch(:reader).close
            slots << state.fetch(:slot)
            on_result&.call(state.fetch(:task), payload, (monotonic - state.fetch(:started)) * 1000)
            pending.reject!(&skip) if skip
            on_complete&.call(completed.length, completed.length + active.length + pending.length)
          end
        end
        completed
      ensure
        active&.each_value do |state|
          stop(state)
          Process.waitpid(state.fetch(:pid)) unless state[:wait_status]
        rescue Errno::ECHILD
          nil
        rescue Errno::EPERM
          Process.detach(state.fetch(:pid)) unless state[:wait_status]
        ensure
          remove_directory(state)
          state.fetch(:reader).close unless state.fetch(:reader).closed?
        end
      end

      def self.spawn_child(task, timeout_ms, slot)
        reader, writer = IO.pipe
        directory = create_directory
        pid = fork do
          ENV["TMPDIR"] = directory if directory
          reader.close
          Process.setpgid(0, 0)
          limit_cpu_time(timeout_ms)
          STDIN.reopen(File::NULL) # rubocop:disable Style/GlobalStdStream -- Tests can replace $stdin.
          $stdout.reopen(File::NULL, "w")
          $stderr.reopen(File::NULL, "w")
          @worker = [Process.pid, writer, Mutex.new]
          payload = begin
            yield(task, slot)
          rescue SignalException => e
            { "status" => "error", "error" => "#{e.class}: #{e.message}", "stopped_by_signal" => true }
          rescue Exception => e # rubocop:disable Lint/RescueException -- Test code may raise SystemExit or a framework Exception subclass.
            { "status" => "error", "error" => "#{e.class}: #{e.message}" }
          end
          finish(payload)
        end
        { task: task, slot: slot, pid: pid, directory: directory, reader: reader, buffer: +"", deadline: monotonic + (timeout_ms / 1000.0) }
      ensure
        writer&.close
        unless pid
          reader&.close
          FileUtils.rm_rf(directory) if directory
        end
      end

      # The system ends a worker that loops after ripr itself was killed. ripr ends the others at their deadline, long before.
      def self.limit_cpu_time(timeout_ms)
        soft, hard = Process.getrlimit(:CPU)
        seconds = [timeout_ms / 100.0, MINIMUM_CPU_SECONDS].max
        Process.setrlimit(:CPU, [soft, seconds].min.ceil, hard)
      rescue SystemCallError, NotImplementedError
        nil
      end

      # A worker ends without the finalizers that delete the temporary files of the tests, so each one gets its own directory.
      # The name is short because the path of a Unix socket has a limit of about 100 bytes.
      def self.create_directory
        File.join(Dir.tmpdir, "ripr-#{SecureRandom.alphanumeric(5)}").tap { |path| Dir.mkdir(path, 0o700) }
      rescue Errno::EEXIST
        retry
      rescue SystemCallError, ArgumentError
        nil
      end

      def self.remove_directory(state)
        FileUtils.rm_rf(state.fetch(:directory)) if state.fetch(:directory)
      end

      # Marks workers that use more bytes than allowed. All of them are measured at once, because that starts a process on macOS.
      def self.check_memory(states, memory)
        now = monotonic
        due = states.select { |state| now >= state.fetch(:check_memory_at) }
        return if due.empty? || !(bytes = memory.call)

        usage = WorkerMemory.usage(due.map { |state| state.fetch(:pid) })
        due.each do |state|
          state[:oversized] = usage.fetch(state.fetch(:pid), 0) > bytes
          state[:check_memory_at] = now + MEMORY_CHECK_SECONDS
        end
      end

      # Lets a worker that passed its deadline end by itself, once. A worker without on_early_finish ignores the signal.
      def self.request_report(state, report_ms)
        return false if state[:report_requested]

        state[:report_requested] = true
        state[:deadline] = monotonic + (report_ms / 1000.0)
        Process.kill("URG", state.fetch(:pid))
        true
      rescue Errno::ESRCH, Errno::EPERM
        false
      end

      # Completes the result of a worker that ends before its block returns. A thread does the work, because a trap cannot lock.
      def self.on_early_finish(&block)
        @early = block
        trap("URG") { Thread.new { finish_early("status" => "timeout") } }
      end

      def self.finish_early(payload)
        finish(@early ? @early.call(payload) : payload)
      end

      # Ends the worker with this result. Does nothing in a process that the tests forked.
      def self.finish(payload)
        pid, writer, lock = @worker
        return unless pid == Process.pid

        # Another thread is already writing its result and ends the process.
        Thread.stop unless lock.try_lock
        writer.write(encode(payload))
        writer.close
        exit! 0
      end

      def self.encode(payload)
        JSON.generate(payload)
      rescue JSON::GeneratorError
        JSON.generate(utf8(payload))
      end

      def self.utf8(value)
        case value
        when Hash then value.to_h { |key, item| [utf8(key), utf8(item)] }
        when Array then value.map { |item| utf8(item) }
        when String
          binary = value.encoding == Encoding::BINARY
          (binary ? value.dup.force_encoding(Encoding::UTF_8) : value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)).scrub
        else value
        end
      end

      def self.drain(state)
        loop { state.fetch(:buffer) << state.fetch(:reader).read_nonblock(65_536) }
      rescue Errno::EINTR
        retry
      rescue IO::WaitReadable
        nil
      rescue EOFError
        state[:eof] = true
      end

      def self.stop_signal(status)
        STOP_SIGNALS.include?(status.termsig) ? { "stopped_by_signal" => true } : {}
      end

      def self.decode(buffer)
        # Freezing makes equal strings share memory. Baseline results repeat each test ID for every site it reaches.
        value = JSON.parse(buffer, freeze: true)
        value.is_a?(Hash) ? value : { "status" => "error", "error" => "child returned a non-object result" }
      rescue JSON::ParserError
        { "status" => "error", "error" => "child exited without a valid result" }
      end

      def self.stop(state)
        pid = state.fetch(:pid)
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill("KILL", pid) unless state[:wait_status]
        rescue Errno::ESRCH
          nil
        end
      end

      def self.monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
