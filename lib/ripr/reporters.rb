# frozen_string_literal: true

require "json"
require "fileutils"
require "pathname"
require "shellwords"
require_relative "core/classifier"
require_relative "core/input_suggestions"
require_relative "core/operators"
require_relative "reporters/html"
require_relative "reporters/kill_matrix"
require_relative "reporters/triage"
require_relative "reporters/comparison_inputs"
require_relative "reporters/literal_inputs"

module Ripr
  module Reporters
    ACTIONS = { "not_reached" => "add_test", "not_infected" => "add_input", "not_propagated" => "add_input",
                "not_revealed" => "strengthen_assertion", "not_detected" => "strengthen_assertion" }.freeze
    HINTS = {
      "not_reached" => "Add a test that executes this method and branch.",
      "not_infected" => "Add boundary inputs that change the mutated expression's value.",
      "not_propagated" => "Try inputs that change the observed method exit, or check whether the mutation is equivalent.",
      "not_revealed" => "Assert the changed return value or exception in the covering test.",
      "not_detected" => "Check the return value and side effects for a missed assertion. Accept only if the mutation is equivalent."
    }.freeze
    UNDIAGNOSED_NOTE = "ripr had no time left to compare the method exits. Test this mutation again to get a diagnosis."
    LOAD_NOTE = "Reached outside a tracked test, possibly during loading or in a background thread. " \
                "Switching cannot change effects already computed before test execution."
    STATIC_NOTE = "This mutation is active before the source loads in a fresh process."
    WEAK_TESTS = 5
    EXCERPT = 120
    MTE_STATUSES = { "killed" => "Killed", "timeout" => "Timeout", "error" => "RuntimeError", "not_reached" => "NoCoverage",
                     "not_infected" => "Survived", "not_detected" => "Survived", "not_propagated" => "Survived",
                     "not_revealed" => "Survived", "accepted" => "Ignored",
                     "static" => "Ignored", "invalid" => "CompileError", "planned" => "Pending", "pending" => "Pending" }.freeze

    def self.agent(results, run, summary = Core::Classifier.summary(results), config: nil, triage: nil)
      gaps = (triage ? triage.gaps : results).filter_map do |mutant|
        status = mutant.fetch("status")
        status = "not_detected" if !triage && status == "not_propagated" && mutant.key?("literal_product")
        diagnosed = Core::Classifier::PROPAGATION.include?(status)
        kind = diagnosed && !triage ? "not_detected" : status
        next unless ACTIONS.key?(kind)

        id = mutant.fetch("id")
        propagated = propagation_hint(mutant) if triage
        condition = branch_condition(mutant) if triage
        hint = if triage && mutant.key?("literal_product")
                 "Try inputs that change the parent expression's value."
               else
                 note = UNDIAGNOSED_NOTE if mutant["undiagnosed"]
                 condition ? branch_hint(condition) : propagated || note || HINTS.fetch(status)
               end
        observed = mutant.fetch("observed", [])
        hint += " Observed operands: #{JSON.generate(observed)}." if status == "not_infected" && !observed.empty?
        suggestion = triage ? input_suggestion(mutant) : Core::InputSuggestions.for(mutant)
        hint += " #{suggestion_message(suggestion)}" if suggestion
        comparison = mutant[:comparison_inputs] if triage
        hint += " #{comparison_message(mutant)}" if comparison
        hint += " #{load_note(mutant)}" if mutant["load_reached"]
        flags = ""
        flags += " --rails" if config && config[:rails]
        flags += " --boot #{Shellwords.escape(config[:boot])}" if config && config[:boot]
        flags += " --static" if mutant["static"]
        operator = mutant.fetch("operator")
        flags += " --operators #{operator}" if Core::Operators::EXTRA_NAMES.include?(operator)
        gap = mutant.slice("id", "full_id", "location", "subject", "operator", "original", "mutated", "observed", "covering_tests",
                           "load_reached")
                    .merge("action" => ACTIONS.fetch(kind), "hint" => hint,
                           "rerun" => "ripr --only #{id}#{flags}", "accept" => "ripr accept #{id}#{flags} --reason \"...\"")
        if triage
          gap["stage"] = status
          gap["priority"] = triage.priorities.fetch(mutant.fetch("full_id"))
          gap["equivalence_suspected"] = true if equivalence_suspected?(mutant)
          gap["comparison_inputs"] = comparison if comparison
          gap["previously_killed_by"] = mutant["previously_killed_by"] if mutant["previously_killed_by"]
        else
          gap["kind"] = kind
          gap["stage"] = status if diagnosed
        end
        gap["critical"] = true if config&.critical?(mutant)
        gap["propagation"] = mutant.fetch("propagation") if mutant.key?("propagation")
        gap["suggested_inputs"] = suggestion.fetch(:inputs) if suggestion
        gap["branch_condition"] = condition if condition
        gap
      end
      if triage
        return { "schema" => "ripr.agent/v2", "run" => run, "summary" => summary, "gaps" => gaps,
                 "methods" => triage.method_cards, "weak_tests" => triage.weak_tests }
      end

      diagnosed = Core::Classifier::PROPAGATION.sum { |status| summary.fetch(status, 0) }
      legacy = summary.except(*Core::Classifier::PROPAGATION).merge("not_detected" => summary.fetch("not_detected") + diagnosed)
      { "schema" => "ripr.agent/v1", "run" => run, "summary" => legacy, "gaps" => gaps }
    end

    def self.mte(results, sources, thresholds)
      by_file = results.group_by { |mutant| mutant.fetch("location").fetch("file") }
      files = sources.to_h do |path, source|
        mutants = by_file.fetch(path, []).map do |mutant|
          location = mutant.fetch("location")
          reason = mutant["accepted"] || mutant["invalid_reason"] || mutant["error"] || mutant.fetch("status")
          suggestion = input_suggestion(mutant)
          reason += ". #{suggestion_message(suggestion)}" if suggestion
          reason += ". #{comparison_message(mutant)}" if mutant[:comparison_inputs]
          reason += ". #{propagation_message(mutant)}" if mutant["propagation"]
          if (condition = branch_condition(mutant))
            reason += ". #{branch_hint(condition)}"
          end
          propagated = propagation_hint(mutant)
          reason += ". #{propagated}" if propagated
          reason += ". #{UNDIAGNOSED_NOTE}" if mutant["undiagnosed"]
          reason += ". #{load_note(mutant)}" if mutant["load_reached"]
          { "id" => mutant.fetch("id"), "mutatorName" => mutant.fetch("operator"), "replacement" => mutant.fetch("mutated"),
            "status" => MTE_STATUSES.fetch(mutant.fetch("status")), "statusReason" => reason,
            "location" => { "start" => { "line" => location.fetch("line"), "column" => location.fetch("column") },
                            "end" => { "line" => location.fetch("end_line"), "column" => location.fetch("end_column") } } }
        end
        [path, { "language" => "ruby", "source" => source, "mutants" => mutants }]
      end
      { "schemaVersion" => "2", "thresholds" => thresholds.slice("high", "low"), "files" => files }
    end

    def self.output_paths(config)
      reporters = config[:reporters]
      paths = []
      paths << File.join(config[:report_dir], "mutation.json") if reporters.intersect?(%w[json html])
      paths << File.join(config[:report_dir], "index.html") if reporters.include?("html")
      paths
    end

    def self.write(results, runner, config, stdout: $stdout, string_samples: {})
      reporters = config[:reporters]
      if reporters.intersect?(%w[text agent-v2 json html])
        results = ComparisonInputs.enrich(results, runner.sources, string_samples: string_samples)
        results = LiteralInputs.enrich(results, runner.sources)
      end
      summary = Core::Classifier.summary(results)
      summary["static"] += runner.static
      critical = config[:dry_run] ? [] : results.select { |mutant| critical_gap?(mutant, config) }
      summary["critical_undetected"] = critical.size unless config[:critical].empty?
      run = { "since" => config[:since], "scope" => config[:scope], "framework" => runner.framework, "metrics" => runner.metrics }
      if reporters.include?("agent-v2") || (reporters.include?("text") && !config[:dry_run])
        triage = Triage.build(results, changed: runner.changed_source_lines, public_subjects: runner.public_subjects)
      end
      matrix = KillMatrix.build(results) if config[:kill_matrix] && !config[:dry_run]
      reporters.each do |name|
        case name
        when "text"
          write_text(stdout, results, summary, runner.metrics, triage, matrix, dry_run: config[:dry_run], critical: critical)
        when "agent"
          stdout.puts JSON.generate(agent(results, run, summary, config: config))
        when "agent-v2"
          report = agent(results, run, summary, config: config, triage: triage)
          report["kill_matrix"] = matrix.to_h.transform_keys(&:to_s) if matrix
          stdout.puts JSON.generate(report)
        when "github"
          results.each do |mutant|
            critical_gap = critical.include?(mutant)
            next unless critical_gap || HINTS.key?(mutant["status"])

            location = mutant.fetch("location")
            path = location.fetch("file")
            if ENV["GITHUB_WORKSPACE"]
              path = Pathname.new(File.expand_path(path)).relative_path_from(Pathname.new(ENV.fetch("GITHUB_WORKSPACE"))).to_s
            end
            file = annotation(path, property: true)
            message = "#{mutant['original']} → #{mutant['mutated']}"
            message += ". #{load_note(mutant)}" if mutant["load_reached"]
            message += ". #{lost_killer_note(mutant)}" if mutant["previously_killed_by"]
            message = annotation(message)
            stdout.puts "::#{critical_gap ? 'error' : 'warning'} file=#{file},line=#{location['line']},col=#{location['column']}," \
                        "title=ripr #{'critical ' if critical_gap}#{mutant['status']}::#{message}"
          end
        when "json", "html"
          FileUtils.mkdir_p(config[:report_dir])
          report = mte(results, runner.sources, config[:thresholds])
          File.write(File.join(config[:report_dir], "mutation.json"), "#{JSON.pretty_generate(report)}\n", encoding: "UTF-8")
          if name == "html"
            stages = results.to_h { |mutant| mutant.values_at("id", "status") }
            HTML.write(report, config[:report_dir], stages: stages)
          end
        end
      end
      summary
    end

    def self.write_text(stdout, results, summary, metrics, triage, matrix, dry_run:, critical: [])
      return results.each { |mutant| write_gap(stdout, [mutant]) } if dry_run

      other = %w[timeout error].map { |status| "#{status.capitalize} #{summary[status]} · " if summary[status].positive? }.join
      stdout.puts "Killed #{summary['killed']} · Survived #{summary['survived']} " \
                  "(#{summary['not_infected']} not infected) · #{other}Score #{summary['score']}%"
      stdout.puts "Reused #{metrics['reused']} · Baseline #{metrics['baseline_tests_run']} tests · " \
                  "#{summary['static']} static variants excluded"
      stdout.puts "Not tested #{summary['pending']}" if summary["pending"].positive?

      unless critical.empty?
        stdout.puts "Not detected in critical files: #{critical.size}"
        critical.each do |mutant|
          file, line = mutant.fetch("location").values_at("file", "line")
          stdout.puts "  #{mutant['status'].tr('_', ' ')} #{file}:#{line} id=#{mutant['id']}"
        end
      end

      groups = triage.gaps.group_by { |mutant| [mutant.fetch("location").fetch("file"), mutant.fetch("subject")] }
      triage.method_cards.each do |method|
        file, subject = method.values_at("file", "subject")
        entries = groups.fetch([file, subject])
        stages = method.fetch("stages").map { |stage, count| "#{count} #{stage.tr('_', ' ')}" }.join(" · ")
        stdout.puts "#{subject} (#{file}) · #{stages} · Start with #{entries.first.fetch('id')}"
        entries.group_by { |mutant| mutant.values_at("status", "location", "original") }.each_value { |gap| write_gap(stdout, gap) }
      end
      return matrix.write_text(stdout) if matrix
      return if triage.weak_tests.empty?

      stdout.puts "Tests that reach mutations without a recorded kill"
      triage.weak_tests.first(WEAK_TESTS).each { |test| stdout.puts "  #{test.fetch('id')} (#{test.fetch('reached')} reached)" }
      hidden = triage.weak_tests.size - WEAK_TESTS
      stdout.puts "  and #{hidden} more. Often another test detected the mutations first. --kill-matrix runs all tests." if hidden.positive?
    end

    # The mutants change the same expression and have the same status.
    def self.write_gap(stdout, mutants)
      status, original, location = mutants.first.values_at("status", "original", "location")
      changes = mutants.map { |mutant| "#{excerpt(mutant['mutated'], original)} id=#{mutant['id']}" }.join(", ")
      stdout.puts "#{status.tr('_', ' ')} #{location['file']}:#{location['line']}:#{location['column']} " \
                  "#{excerpt(original, mutants.first['mutated'])} → #{changes}"
      mutants.flat_map { |mutant| gap_notes(mutant) }.uniq.each { |note| stdout.puts "  #{note}" }
    end

    # Shortens long code, but keeps the part that differs from the other code.
    def self.excerpt(code, other)
      return code.inspect if code.length <= EXCERPT

      shorter = [code.length, other.length].min
      same_start = (0...shorter).find { |index| code[index] != other[index] } || shorter
      same_end = (1..(shorter - same_start)).find { |index| code[-index] != other[-index] }&.pred || (shorter - same_start)
      first = [same_start - 40, 0].max
      last = [code.length - same_end + 40, code.length].min
      text = code[first...last]
      text = "#{text[0, 80]} ... #{text[-40..]}" if text.length > EXCERPT
      "#{'... ' if first.positive?}#{text}#{' ...' if last < code.length}".inspect
    end

    def self.gap_notes(mutant)
      condition = branch_condition(mutant)
      suggestion = input_suggestion(mutant)
      [
        ("observed: #{JSON.generate(mutant['observed'])}" unless mutant.fetch("observed", []).empty?),
        (propagation_message(mutant) if mutant["propagation"]),
        (branch_hint(condition) if condition),
        propagation_hint(mutant),
        (UNDIAGNOSED_NOTE if mutant["undiagnosed"]),
        ("suggested inputs: #{JSON.generate(suggestion.fetch(:inputs))}" if suggestion),
        suggestion&.fetch(:reason, nil),
        (comparison_message(mutant) if mutant[:comparison_inputs]),
        (load_note(mutant) if mutant["load_reached"]),
        (lost_killer_note(mutant) if mutant["previously_killed_by"])
      ].compact
    end

    def self.lost_killer_note(mutant)
      "#{mutant['previously_killed_by']} detected this mutation before, and the method has not changed"
    end

    def self.critical_gap?(mutant, config)
      !%w[killed timeout accepted static invalid].include?(mutant.fetch("status")) && config.critical?(mutant)
    end

    def self.annotation(value, property: false)
      escaped = value.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
      property ? escaped.gsub(":", "%3A").gsub(",", "%2C") : escaped
    end

    def self.load_note(mutant)
      mutant["static"] ? STATIC_NOTE : LOAD_NOTE
    end

    def self.branch_condition(mutant)
      mutant["branch_condition"] if mutant.fetch("status") == "not_reached"
    end

    def self.branch_hint(condition)
      "To reach this branch, #{condition.fetch('expression')} must match #{condition.fetch('patterns').join(' or ')} after earlier clauses."
    end

    def self.comparison_message(mutant)
      inputs = mutant.fetch(:comparison_inputs)
      subject = mutant.fetch("subject")
      values = inputs.fetch("values")
      klass = Value::CLASS_OF.bind_call(values.first)
      sign = Value::VALUE_COMPARATORS.fetch(klass).fetch(:<=>).bind_call(*values)
      display = klass == String ? "[#{values.map { |value| Value::STRING_DUMP.bind_call(value) }.join(',')}]" : JSON.generate(values)
      "Use fixture instances for #{subject} with values #{display} for " \
        "#{inputs.fetch('left')} <=> #{inputs.fetch('right')} and make #{inputs.fetch('zero_comparisons').join(' and ')} return zero. " \
        "Assert (left <=> right) == #{sign} and (right <=> left) == #{-sign}. " \
        "Field values were sampled independently in #{subject.delete_suffix('#<=>')}#==."
    end

    def self.suggestion_message(suggestion)
      ["Try operand pairs #{JSON.generate(suggestion.fetch(:inputs))}.", suggestion[:reason]].compact.join(" ")
    end

    def self.input_suggestion(mutant)
      mutant[:literal_suggestion] || Core::InputSuggestions.for(mutant)
    end

    def self.propagation_hint(mutant)
      return unless mutant.fetch("status") == "not_propagated" || mutant.key?("constant_condition")
      return if mutant.key?("literal_product")

      connector = connector_hint(mutant) if mutant["operator"] == "boolean_connector"
      if mutant.key?("constant_condition") && !connector
        value = mutant["constant_condition"]
        place = mutant["operator"] == "statement_removal" ? "of this statement" : "around this mutation"
        return "The condition #{place} was always #{value} in the tests. Add a test where it is #{!value}."
      end

      return connector unless equivalence_suspected?(mutant)

      [connector, "Possible equivalent mutation. Observed method exits matched in all #{covering_count(mutant)} covering tests.",
       "Review side effects before accepting."].compact.join(" ")
    end

    def self.equivalence_suspected?(mutant)
      mutant.fetch("status") == "not_propagated" && !mutant.key?("literal_product") && !mutant.key?("constant_condition") &&
        covering_count(mutant) >= 3
    end

    def self.covering_count(mutant)
      mutant.fetch("covering_tests", []).uniq { |test| test.fetch("id") }.size
    end

    # In a condition, && and || differ only if one operand is true and the other one is false.
    def self.connector_hint(mutant)
      node = Prism.parse(mutant.fetch("original")).value.statements.body.first
      operands = [node.left, node.right].map(&:slice) if node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode)
      sides = if operands&.all? { |operand| operand.length <= 60 && !operand.include?("\n") }
                "one of `#{operands.first}` and `#{operands.last}`"
              else
                "one side of the expression"
              end
      "Add a test where only #{sides} is true."
    end

    def self.propagation_message(mutant)
      proof = mutant.fetch("propagation")
      test = mutant.fetch("covering_tests").find { |entry| entry["id"] == proof.fetch("test_id") }
      location = test ? "#{test.fetch('file')}:#{test.fetch('line')}" : proof.fetch("test_id")
      occurrence = proof["observation"] == "implicit_return" ? "implicit return" : "call"
      "#{mutant.fetch('subject')} #{describe_exit(proof.fetch('original'))} → " \
        "#{describe_exit(proof.fetch('mutant'))} in #{location} (#{occurrence} #{proof.fetch('call')})."
    end

    def self.describe_exit(exit)
      kind, value = exit
      case kind
      when "return" then "returned #{display_value(value)}"
      when "return_type" then "returned an instance of #{value}"
      when "raise" then "raised #{value}"
      when "not_called" then "was not called"
      when "ambiguous_exit" then "returned nil or raised an exception"
      else "had an unknown exit"
      end
    end

    def self.display_value(token)
      ruby_value(token).inspect
    rescue ArgumentError, TypeError, NoMethodError, EncodingError
      JSON.generate(token)
    end

    def self.ruby_value(token)
      kind, *fields = token
      case kind
      when "TrueClass", "FalseClass", "NilClass", "Integer" then fields.first
      when "Float" then token_bytes(fields.first).unpack1("G")
      when "String" then token_bytes(fields.last)
      when "Symbol" then token_bytes(fields.first).to_sym
      when "Rational" then Rational(*fields)
      when "Array" then fields.last.map { |item| ruby_value(item) }
      when "Hash" then fields.last.drop(1).to_h { |key, item| [ruby_value(key), ruby_value(item)] }
      when "Range"
        exclude_end, first, last = fields.last
        Range.new(ruby_value(first), ruby_value(last), exclude_end)
      else raise ArgumentError, "unsupported value token"
      end
    end

    def self.token_bytes((encoding, hex))
      [hex].pack("H*").force_encoding(encoding)
    end

    private_class_method :comparison_message, :suggestion_message, :input_suggestion, :propagation_hint, :propagation_message,
                         :describe_exit, :display_value, :ruby_value, :token_bytes, :critical_gap?, :lost_killer_note,
                         :write_text, :write_gap, :gap_notes, :equivalence_suspected?, :covering_count, :connector_hint,
                         :excerpt

    def self.html(report)
      HTML.render(report)
    end
  end
end
