# frozen_string_literal: true

require "io/wait"
require "json"
require "open3"
require "rbconfig"
require "timeout"
require "tmpdir"
require "ripr/engine/child" if File.file?(File.expand_path("../lib/ripr/engine/child.rb", __dir__))
require "ripr/core/classifier" if File.file?(File.expand_path("../lib/ripr/core/classifier.rb", __dir__))

RSpec.describe "mutation execution" do
  def run_worker_program(code)
    lib = File.expand_path("../lib", __dir__)
    Open3.capture3(RbConfig.ruby, "-I", lib, "-rripr/engine/child", "-e", code)
  end

  it "maps groups in their own processes and repeats the work of a process that failed" do
    parent = Process.pid
    results = Ripr::Engine::Child.map([[1], [2], [3]]) do |group|
      exit!(1) if group == [2] && Process.pid != parent
      raise "failed" if group == [3] && Process.pid != parent

      [group.sum, Process.pid == parent]
    end
    expect(results).to eq([[1, false], [2, true], [3, true]])
    expect { Process.waitpid(-1) }.to raise_error(Errno::ECHILD)
    failing = ->(value) { raise ArgumentError, "bad #{value}" }
    expect { Ripr::Engine::Child.map([1, 2], &failing) }.to raise_error(ArgumentError, "bad 1")
  end

  it "reports worker progress from the parent as each task finishes" do
    updates = []
    parent = Process.pid
    results = Timeout.timeout(5) do
      Ripr::Engine::Child.batch([1, 2], jobs: 2, timeout: ->(_) { 1000 },
                                        on_complete: ->(done, total) { updates << [Process.pid, done, total] }) do |task|
        { "value" => task }
      end
    end
    expect(results.to_h).to eq(1 => { "value" => 1 }, 2 => { "value" => 2 })
    expect(updates).to eq([[parent, 0, 2], [parent, 1, 2], [parent, 2, 2]])
  end

  it "reports each result and its wall time in milliseconds from the parent" do
    parent = Process.pid
    reports = []
    clock = 10.0
    allow(Ripr::Engine::Child).to receive(:monotonic) { clock }
    allow(Process).to receive(:waitpid2).and_wrap_original do |wait, *arguments|
      waited = wait.call(*arguments)
      clock += 0.125 if waited
      waited
    end
    report = ->(task, payload, milliseconds) { reports << [Process.pid, task, payload, milliseconds] }
    results = Timeout.timeout(5) do
      Ripr::Engine::Child.batch(%i[first second], jobs: 2, timeout: ->(_) { 1000 }, on_result: report) do |task|
        { "task" => task.to_s }
      end
    end

    expect(results.to_h).to eq(first: { "task" => "first" }, second: { "task" => "second" })
    expect(reports.map { |pid, task, payload, _| [pid, task, payload] })
      .to eq(results.map { |task, payload| [parent, task, payload] })
    expect(reports.map(&:last)).to eq([125.0, 250.0])
  end

  it "isolates state and drains results larger than a pipe buffer" do
    result = Timeout.timeout(5) do
      Ripr::Engine::Child.call(timeout_ms: 1000) { { "value" => "x" * 200_000 } }
    end
    expect(result.fetch("value").size).to eq(200_000)
  end

  it "drains unread results from an exited worker" do
    reader = worker_pid = nil
    allow(IO).to receive(:select).and_wrap_original do |select, readers, *arguments|
      reader = readers.fetch(0)
      select.call(readers, *arguments)
      nil
    end
    allow(Process).to receive(:waitpid2).and_wrap_original do |wait, pid, flags|
      worker_pid = pid
      wait.call(pid, flags)
    end

    result = Ripr::Engine::Child.call(timeout_ms: 1000) { { "answer" => 42 } }

    expect(result).to eq("answer" => 42)
    expect(reader).to be_closed
    expect { Process.waitpid(worker_pid) }.to raise_error(Errno::ECHILD)
  end

  it "limits the CPU time of a worker, which nothing else ends after ripr was killed" do
    limits = [1000, 30_000].map { |timeout_ms| Ripr::Engine::Child.call(timeout_ms:) { { "limit" => Process.getrlimit(:CPU).first } } }
    expect(limits).to eq([{ "limit" => 60 }, { "limit" => 300 }])
  end

  it "assigns each concurrent worker a distinct database slot and reuses slots for pending tasks" do
    tasks = [1, 2, 3, 4].freeze
    result = Ripr::Engine::Child.batch(tasks, jobs: 2, timeout: ->(_) { 1000 }) do |_task, slot|
      { "slot" => slot }
    end
    slots = result.to_h.transform_values { |outcome| outcome.fetch("slot") }
    expect(slots.keys).to match_array(tasks)
    expect(slots.values_at(1, 2)).to contain_exactly(0, 1)
    expect(slots.values_at(3, 4)).to all(be_between(0, 1))
  end

  it "runs each task in the slot it asks for without idling the other slots" do
    tasks = [[1, "a"], [1, "b"], [0, "c"]].freeze
    result = Ripr::Engine::Child.batch(tasks, jobs: 2, timeout: ->(_) { 5000 }, slot_for: :first.to_proc) do |_task, slot|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep 0.3
      { "slot" => slot, "started" => started, "finished" => Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    end.to_h

    expect(result.transform_values { |outcome| outcome.fetch("slot") }).to eq([1, "a"] => 1, [1, "b"] => 1, [0, "c"] => 0)
    first, second, other = result.values_at(*tasks)
    expect(second.fetch("started")).to be >= first.fetch("finished")
    expect(other.fetch("started")).to be < first.fetch("finished")
  end

  it "reports the result of the worker and not of a process it forked" do
    result = Ripr::Engine::Child.call(timeout_ms: 5000) do
      Process.wait(fork do
        Ripr::Engine::Child.finish("process" => "nested")
        exit!(0)
      end)
      Ripr::Engine::Child.finish("process" => "worker")
      { "process" => "block" }
    end

    expect(result).to eq("process" => "worker")
  end

  it "keeps reading a worker's result after a signal interrupts the read" do
    reads = ['{"value":', Errno::EINTR, "1}", Errno::EINTR, EOFError]
    reader = instance_double(IO)
    allow(reader).to receive(:read_nonblock) { reads.shift.then { |read| read.is_a?(String) ? read : raise(read) } }
    state = { reader: reader, buffer: +"" }

    Ripr::Engine::Child.drain(state)
    expect(state).to include(buffer: '{"value":1}', eof: true)
  end

  it "stops and reaps a timed-out worker before it can finish" do
    Dir.mktmpdir do |directory|
      worker_pid = File.join(directory, "worker.pid")
      finished = File.join(directory, "finished")
      result = Ripr::Engine::Child.call(timeout_ms: 200) do
        File.write(worker_pid, Process.pid.to_s)
        sleep 1
        File.write(finished, "finished")
        { "success" => true }
      end

      expect(result).to eq("status" => "timeout")
      expect(File.exist?(finished)).to be(false)
      expect { Process.waitpid(Integer(File.read(worker_pid))) }.to raise_error(Errno::ECHILD)
    end
  end

  it "stops a timed-out worker after its test joins another process group" do
    parent_group = Process.getpgrp
    Dir.mktmpdir do |directory|
      worker_pid = File.join(directory, "worker.pid")
      finished = File.join(directory, "finished")
      result = Ripr::Engine::Child.call(timeout_ms: 500) do
        Process.setpgid(0, parent_group)
        File.write(worker_pid, Process.pid.to_s)
        sleep 2
        File.write(finished, "finished")
        { "success" => true }
      end

      expect(result).to eq("status" => "timeout")
      expect(File.exist?(finished)).to be(false)
      expect { Process.waitpid(Integer(File.read(worker_pid))) }.to raise_error(Errno::ECHILD)
    end
  end

  it "keeps completed results and reaps timed-out workers when process-group signals are denied" do
    signalled = []
    allow(Process).to receive(:kill).and_wrap_original do |kill, signal, pid|
      raise Errno::EPERM if pid.negative?

      signalled << pid
      kill.call(signal, pid)
    end

    completed = Ripr::Engine::Child.call(timeout_ms: 1000) { { "answer" => 42 } }
    expect(completed).to eq("answer" => 42)
    expect(signalled).to be_empty

    timed_out = Ripr::Engine::Child.call(timeout_ms: 200) { sleep 1 }
    expect(timed_out).to eq("status" => "timeout")
    expect(signalled.length).to eq(1)
    expect { Process.waitpid(signalled.first) }.to raise_error(Errno::ECHILD)
  end

  it "does not block on a timed-out worker when its individual signal is also denied" do
    original_kill = Process.method(:kill)
    worker_pid = nil
    allow(Process).to receive(:kill) do |_signal, pid|
      worker_pid = pid.abs
      raise Errno::EPERM
    end
    allow(Process).to receive(:detach).and_call_original

    expect do
      Timeout.timeout(3) { Ripr::Engine::Child.call(timeout_ms: 200) { sleep 5 } }
    end.to raise_error(Errno::EPERM)
    expect(Process).to have_received(:detach).with(worker_pid).once
  ensure
    if worker_pid
      begin
        original_kill.call("KILL", worker_pid)
      rescue Errno::ESRCH
        nil
      end
      begin
        Process.waitpid(worker_pid)
      rescue Errno::ECHILD
        nil
      end
    end
  end

  it "reports why a worker failed to return an object" do
    abrupt = Ripr::Engine::Child.call(timeout_ms: 1000) { exit! 9 }
    array = Ripr::Engine::Child.call(timeout_ms: 1000) { [1, 2] }
    expect(abrupt).to eq("status" => "error", "error" => "child exited without a valid result")
    expect(array).to eq("status" => "error", "error" => "child returned a non-object result")
  end

  it "returns a worker result whose failure text is not valid UTF-8" do
    result = Ripr::Engine::Child.call(timeout_ms: 1000) do
      { "success" => false, "failures" => [{ "id" => "t", "message" => "bad \xff", "detail" => "\xE6\x97\xA5\xff".b }] }
    end
    expect(result).to eq("success" => false, "failures" => [{ "id" => "t", "message" => "bad \uFFFD", "detail" => "\u65E5\uFFFD" }])
    raised = Ripr::Engine::Child.call(timeout_ms: 1000) { raise "bad \xff" }
    expect(raised).to eq("status" => "error", "error" => "RuntimeError: bad \uFFFD")
  end

  it "gives a worker no input, so that it cannot wait for the terminal" do
    reader, writer = IO.pipe
    original = $stdin.dup
    $stdin.reopen(reader)
    result = Ripr::Engine::Child.call(timeout_ms: 2000) { { "input" => $stdin.read } }

    expect(result).to eq("input" => "")
  ensure
    $stdin.reopen(original)
    [reader, writer, original].each(&:close)
  end

  it "converts a worker's SystemExit to a structured result with its explanation" do
    result = Ripr::Engine::Child.call(timeout_ms: 1000) { raise SystemExit.new(9, "worker requested shutdown") }
    expect(result).to eq("status" => "error", "error" => "SystemExit: worker requested shutdown")
  end

  it "keeps worker output separate from the parent's report and diagnostics" do
    code = <<~RUBY
      result = Ripr::Engine::Child.call(timeout_ms: 1000) do
        $stdout.puts("worker stdout")
        $stdout.flush
        $stderr.puts("worker stderr")
        $stderr.flush
        { "answer" => 42 }
      end
      puts JSON.generate(result)
      warn "parent diagnostic"
    RUBY
    output, error, status = run_worker_program(code)
    expect(status).to be_success
    expect(JSON.parse(output)).to eq("answer" => 42)
    expect(error).to eq("parent diagnostic\n")
  end

  it "releases worker pipes after successful and interrupted batches without waiting for garbage collection" do
    code = <<~RUBY
      descriptors = -> { Dir.children("/dev/fd").size }
      GC.disable
      before = descriptors.call
      3.times { Ripr::Engine::Child.call(timeout_ms: 1000) { {} } }
      after_completion = descriptors.call
      timeout = ->(task) { task == :first ? 1000 : (raise ArgumentError, "invalid timeout") }
      begin
        Ripr::Engine::Child.batch(%i[first second], jobs: 2, timeout: timeout) do
          sleep 0.5
          {}
        end
      rescue ArgumentError
        after_interruption = descriptors.call
      end
      puts JSON.generate([after_completion - before, after_interruption - after_completion])
    RUBY
    output, error, status = run_worker_program(code)
    expect(status).to be_success, error
    expect(JSON.parse(output)).to eq([0, 0])
  end

  it "releases both pipe ends when a worker cannot fork" do
    code = <<~RUBY
      child = Ripr::Engine::Child
      child.define_singleton_method(:fork) { raise Errno::EAGAIN }
      GC.disable
      ENV["TMPDIR"] = Dir.mktmpdir("ripr-fork-failure")
      before = Dir.children("/dev/fd").size
      3.times do
        begin
          child.call(timeout_ms: 1000) { raise "ran a failed worker" }
          raise "expected fork to fail"
        rescue Errno::EAGAIN
          nil
        end
      end
      puts Dir.children("/dev/fd").size - before + Dir.children(ENV["TMPDIR"]).size
      Dir.rmdir(ENV["TMPDIR"])
    RUBY
    output, error, status = run_worker_program(code)
    expect(status).to be_success, error
    expect(Integer(output)).to eq(0)
  end

  it "preserves the system error when a worker pipe cannot be opened" do
    code = <<~RUBY
      Process.setrlimit(:NOFILE, 0)
      begin
        Ripr::Engine::Child.call(timeout_ms: 1000) { {} }
      rescue SystemCallError => error
        puts error.class.name
      end
    RUBY
    output, error, status = run_worker_program(code)
    expect(status).to be_success, error
    expect(output).to eq("Errno::EMFILE\n")
  end

  it "stops and reaps running workers if a later task cannot be scheduled" do
    Dir.mktmpdir do |directory|
      finished = File.join(directory, "finished")
      IO.pipe do |reader, writer|
        pid = nil
        timeout = lambda do |task|
          next 1500 if task == :first

          raise "first worker did not start" unless reader.wait_readable(1)

          pid = Integer(reader.gets)
          raise ArgumentError, "invalid timeout for second task"
        end
        expect do
          Ripr::Engine::Child.batch(%i[first second], jobs: 2, timeout: timeout) do
            writer.puts(Process.pid)
            writer.flush
            sleep 1
            File.write(finished, "finished")
            {}
          end
        end.to raise_error(ArgumentError, "invalid timeout for second task")
        expect(File.exist?(finished)).to be(false)
        expect { Process.waitpid(pid) }.to raise_error(Errno::ECHILD)
      end
    end
  end

  it "counts survivors and errors in the score denominator" do
    statuses = %w[killed timeout not_reached not_infected not_detected not_propagated not_revealed error accepted invalid static]
    results = statuses.map { |status| { "status" => status } }
    summary = Ripr::Core::Classifier.summary(results)
    expect(summary.fetch("score")).to eq(25.0)
    expect(summary.fetch("survived")).to eq(5)
    expect(Ripr::Core::Classifier.summary(%w[killed error error].map { |status| { "status" => status } }).fetch("score")).to eq(33.3)
  end

  it "collects a completed worker and stops its grandchild even when it holds the pipe open" do
    IO.pipe do |reader, writer|
      result = Ripr::Engine::Child.call(timeout_ms: 1000) do
        fork do
          sleep 2
          writer.write("grandchild is still running")
          exit! 0
        end
        { "success" => true }
      end
      writer.close
      expect(result).to eq("success" => true)
      expect(reader.wait_readable(1)).to eq(reader)
      expect(reader.read).to eq("")
    end
  end
end
