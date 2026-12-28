# frozen_string_literal: true

require "objspace"

module Ripr
  module Value
    TYPES = [Integer, Float, Rational, String, Symbol, NilClass, TrueClass, FalseClass].freeze
    PROBE_METHODS = %i[>= > <= < <=> == != + - * / % coerce method_missing ! encoding [] encode to_s].freeze
    CLASS_OF = Object.instance_method(:class)
    # Returns the singleton class of a value that has one. It is faster than CLASS_OF, which also allocates objects.
    INTERNAL_CLASS_OF = ObjectSpace.method(:internal_class_of)
    SINGLETON_CLASS = Object.instance_method(:singleton_class)
    SINGLETON_METHODS = Object.instance_method(:singleton_methods)
    PRIVATE_METHODS = Object.instance_method(:private_methods)
    PRIVATE_INSTANCE_METHODS = Module.instance_method(:private_instance_methods)
    INSTANCE_METHOD = Module.instance_method(:instance_method)
    PUBLIC_METHOD = Module.instance_method(:method_defined?)
    PRIVATE_METHOD = Module.instance_method(:private_method_defined?)
    SUPERCLASS = Class.instance_method(:superclass)
    IDENTITY = BasicObject.instance_method(:equal?)
    NAME = Module.instance_method(:name)
    FROZEN = Object.instance_method(:frozen?)
    FREEZE = Object.instance_method(:freeze)
    ARRAY_SIZE = Array.instance_method(:size)
    ARRAY_AT = Array.instance_method(:[])
    ARRAY_PUSH = Array.instance_method(:<<)
    ARRAY_PACK = Array.instance_method(:pack)
    STRING_EQ = String.instance_method(:==)
    STRING_DUMP = String.instance_method(:dump)
    STRING_SAMPLE_ACCESSORS = %i[encoding length valid_encoding?].to_h { |name| [name, String.instance_method(name)] }.freeze
    STRING_SAMPLES_NATIVE = STRING_SAMPLE_ACCESSORS.merge(:== => STRING_EQ).all? do |name, method|
      method.source_location.nil? && method.original_name == name
    end
    INTEGER_EQ = Integer.instance_method(:==)
    FLOAT_NAN = Float.instance_method(:nan?)
    HASH_IDENTITY = Hash.instance_method(:compare_by_identity)
    HASH_KEY = Hash.instance_method(:key?)
    HASH_SET = Hash.instance_method(:[]=)
    ARRAY_COPY_OPS = %i[+ -].to_h { |name| [name, INSTANCE_METHOD.bind_call(Array, name)] }.freeze
    INTERNAL_ACCESSORS = {
      unpack1: "<internal:pack>", to_s: "<internal:symbol>", bit_length: "<internal:numeric>", frozen?: "<internal:kernel>"
    }.freeze
    PAYLOAD_ACCESSORS = {
      Array => %i[each size []], Hash => %i[each_pair size compare_by_identity? default default_proc],
      Range => %i[begin end exclude_end?], Data => %i[members deconstruct],
      String => %i[bytesize unpack1 encoding], Symbol => %i[to_s], Integer => %i[bit_length],
      Rational => %i[numerator denominator]
    }.to_h do |klass, names|
      [klass, names.to_h { |name| [name, INSTANCE_METHOD.bind_call(klass, name)] }.freeze]
    end.freeze
    VALUE_METHODS = %i[== != eql? hash <=> to_ary to_hash respond_to_missing? method_missing frozen?].freeze
    VALUE_COMPARATORS = [*TYPES, Array, Hash, Range, Data].to_h do |klass|
      methods = VALUE_METHODS.to_h do |name|
        method = INSTANCE_METHOD.bind_call(klass, name) if PUBLIC_METHOD.bind_call(klass, name) || PRIVATE_METHOD.bind_call(klass, name)
        [name, method]
      end
      [klass, methods.freeze]
    end.freeze

    module_function

    # Skips the core operators of the classes in intact, and adds each class that it checks.
    def scalar?(value, intact = {})
      klass = INTERNAL_CLASS_OF.call(value)
      unless TYPES.include?(klass)
        klass = CLASS_OF.bind_call(value)
        return false unless TYPES.include?(klass) && plain_operators?(value)
      end

      intact[klass] ||= core_ops_intact?(klass)
    end

    def class_of(value)
      klass = INTERNAL_CLASS_OF.call(value)
      TYPES.include?(klass) ? klass : CLASS_OF.bind_call(value)
    end

    def plain_operators?(value)
      SINGLETON_METHODS.bind_call(value).empty? && !PRIVATE_METHODS.bind_call(value, false).intersect?(PROBE_METHODS)
    end

    def pure?(value)
      TYPES.include?(CLASS_OF.bind_call(value)) ? scalar?(value) : !snapshot(value).nil?
    end

    def core_ops_intact?(klass)
      PROBE_METHODS.all? do |name|
        next true unless klass.method_defined?(name) || klass.private_method_defined?(name)

        method = klass.instance_method(name)
        method.source_location.nil? && method.original_name == name
      end
    end

    def same?(left, right)
      return same_scalar?(left, right) if TYPES.include?(CLASS_OF.bind_call(left))

      a = snapshot(left)
      b = snapshot(right) if a
      a && b ? same_token?(a, b) : false
    end

    def same_scalar?(left, right, intact = {})
      klass = class_of(left)
      return IDENTITY.bind_call(left, right) if [TrueClass, FalseClass].include?(klass)
      return false unless IDENTITY.bind_call(klass, class_of(right)) && scalar?(left, intact) && scalar?(right, intact)
      return ARRAY_PACK.bind_call([left], "G") == ARRAY_PACK.bind_call([right], "G") if klass == Float
      return left.encoding == right.encoding && left == right if klass == String

      left == right
    end

    def snapshot(value)
      Snapshot.new.call(value)
    rescue TypeError, RuntimeError
      nil
    end

    def array_copy_operands?(left, right)
      return false unless RUBY_ENGINE == "ruby"
      return false unless IDENTITY.bind_call(CLASS_OF.bind_call(left), Array) && IDENTITY.bind_call(CLASS_OF.bind_call(right), Array)
      return false unless methods_match?(Array, PAYLOAD_ACCESSORS.fetch(Array))

      ARRAY_SIZE.bind_call(right).zero? && methods_match?(SINGLETON_CLASS.bind_call(left), ARRAY_COPY_OPS)
    end

    def empty_array_copy?(left, right, result)
      return false unless IDENTITY.bind_call(CLASS_OF.bind_call(result), Array) && array_copy_operands?(left, right)
      return false unless snapshot(left) && snapshot(right) && snapshot(result) && !FROZEN.bind_call(result)
      return false if IDENTITY.bind_call(left, result) || IDENTITY.bind_call(right, result)

      # CRuby's native + and - with an empty right operand both return fresh shallow copies.
      size = ARRAY_SIZE.bind_call(left)
      size == ARRAY_SIZE.bind_call(result) && size.times.all? do |index|
        IDENTITY.bind_call(ARRAY_AT.bind_call(left, index), ARRAY_AT.bind_call(result, index))
      end
    end

    def methods_match?(klass, expected)
      expected.all? do |name, method|
        next !PUBLIC_METHOD.bind_call(klass, name) && !PRIVATE_METHOD.bind_call(klass, name) unless method

        location = method.source_location
        method.original_name == name && (location.nil? || location.first == INTERNAL_ACCESSORS[name]) &&
          INSTANCE_METHOD.bind_call(klass, name) == method
      end
    rescue NameError
      false
    end

    def same_token?(left, right)
      return true if IDENTITY.bind_call(left, right)

      klass = CLASS_OF.bind_call(left)
      return false unless IDENTITY.bind_call(klass, CLASS_OF.bind_call(right))
      return STRING_EQ.bind_call(left, right) if IDENTITY.bind_call(klass, String)
      return INTEGER_EQ.bind_call(left, right) if IDENTITY.bind_call(klass, Integer)
      return false unless IDENTITY.bind_call(klass, Array)

      size = ARRAY_SIZE.bind_call(left)
      size == ARRAY_SIZE.bind_call(right) && size.times.all? do |index|
        same_token?(ARRAY_AT.bind_call(left, index), ARRAY_AT.bind_call(right, index))
      end
    end
    private_class_method :same_token?

    def sample(value)
      case NAME.bind_call(class_of(value))
      when "String" then value[0, 32].encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      when "Symbol", "Rational" then value.to_s
      when "Float" then value < Float::INFINITY && value > -Float::INFINITY ? value : value.to_s
      else value
      end
    end

    def string_sample?(value, sample)
      CLASS_OF.bind_call(value) == String && STRING_SAMPLES_NATIVE &&
        IDENTITY.bind_call(STRING_SAMPLE_ACCESSORS.fetch(:encoding).bind_call(value), Encoding::UTF_8) && STRING_EQ.bind_call(value, sample)
    end

    def string_samples?(samples, observed)
      samples.is_a?(Hash) && (samples.empty? || STRING_SAMPLES_NATIVE) && samples.all? do |site, pairs|
        site.is_a?(String) && pairs.is_a?(Array) && pairs.size.between?(1, 3) && pairs.all? do |pair|
          pair.is_a?(Array) && pair.size == 2 && pair.all? do |value|
            CLASS_OF.bind_call(value) == String &&
              IDENTITY.bind_call(STRING_SAMPLE_ACCESSORS.fetch(:encoding).bind_call(value), Encoding::UTF_8) &&
              STRING_SAMPLE_ACCESSORS.fetch(:length).bind_call(value) <= 32 &&
              STRING_SAMPLE_ACCESSORS.fetch(:valid_encoding?).bind_call(value)
          end && observed.fetch(site, []).include?(pair)
        end
      end
    end

    class Snapshot
      MAX_DEPTH = 4
      MAX_ITEMS = 32
      MAX_NODES = 128
      MAX_BYTES = 1_024
      INSTANCE_VARIABLES = Object.instance_method(:instance_variables)
      INSTANCE_ID = BasicObject.instance_method(:__id__)
      ENCODING_NAME = Encoding.instance_method(:name)

      def call(value)
        @remaining = MAX_NODES
        @seen = HASH_IDENTITY.bind_call({})
        catch(:ripr_unknown_value) { encode(value, 0) }
      end

      private

      def encode(value, depth)
        @remaining -= 1
        unknown if depth > MAX_DEPTH || @remaining.negative?

        klass = CLASS_OF.bind_call(value)
        return scalar(value, klass) if TYPES.include?(klass)

        owner = [Array, Hash, Range].find { |type| IDENTITY.bind_call(klass, type) }
        owner ||= Data if IDENTITY.bind_call(SUPERCLASS.bind_call(klass), Data)
        unknown unless owner && Value.methods_match?(klass, VALUE_COMPARATORS.fetch(owner))
        unknown unless plain?(value, klass, owner)
        unknown unless Value.methods_match?(klass, PAYLOAD_ACCESSORS.fetch(owner))

        track(value)
        token(kind(value, owner), FROZEN.bind_call(value), contents(value, owner, depth + 1))
      end

      def plain?(value, klass, owner)
        return false unless SINGLETON_METHODS.bind_call(value).empty? && INSTANCE_VARIABLES.bind_call(value).empty?

        singleton = SINGLETON_CLASS.bind_call(value)
        return false unless PRIVATE_INSTANCE_METHODS.bind_call(singleton, false).empty?

        Value.methods_match?(singleton, VALUE_COMPARATORS.fetch(owner))
      rescue TypeError
        IDENTITY.bind_call(klass, String) && FROZEN.bind_call(value)
      end

      def method_for(klass, name)
        INSTANCE_METHOD.bind_call(klass, name)
      rescue NameError
        nil
      end

      def track(value)
        unknown if HASH_KEY.bind_call(@seen, value)

        HASH_SET.bind_call(@seen, value, true)
      end

      def scalar(value, klass)
        unknown unless Value.methods_match?(klass, VALUE_COMPARATORS.fetch(klass))
        accessors = PAYLOAD_ACCESSORS[klass]
        unknown if accessors && !Value.methods_match?(klass, accessors)

        case NAME.bind_call(klass)
        when "String"
          unknown unless plain?(value, klass, String)

          track(value)
          token("String", FROZEN.bind_call(value), string(value))
        when "Symbol" then token("Symbol", string(access(Symbol, :to_s, value)))
        when "Float" then token("Float", string(ARRAY_PACK.bind_call([value], "G")))
        when "Rational"
          token("Rational", integer(access(Rational, :numerator, value)), integer(access(Rational, :denominator, value)))
        when "Integer" then token("Integer", integer(value))
        else token(FREEZE.bind_call(NAME.bind_call(klass)), value)
        end
      end

      def integer(value)
        unknown if access(Integer, :bit_length, value) > MAX_BYTES * 8

        value
      end

      def string(value)
        unknown if access(String, :bytesize, value) > MAX_BYTES

        encoding = access(String, :encoding, value)
        token(FREEZE.bind_call(ENCODING_NAME.bind_call(encoding)), FREEZE.bind_call(access(String, :unpack1, value, "H*")))
      end

      def kind(value, owner)
        return FREEZE.bind_call(NAME.bind_call(owner)) unless IDENTITY.bind_call(owner, Data)

        klass = CLASS_OF.bind_call(value)
        token("Data", FREEZE.bind_call(NAME.bind_call(klass)), INSTANCE_ID.bind_call(klass))
      end

      def contents(value, owner, depth)
        case NAME.bind_call(owner)
        when "Array"
          unknown if access(Array, :size, value) > MAX_ITEMS

          items = []
          access(Array, :each, value) { |item| ARRAY_PUSH.bind_call(items, encode(item, depth)) }
          FREEZE.bind_call(items)
        when "Hash"
          hash_contents(value, depth)
        when "Range"
          token(access(Range, :exclude_end?, value), encode(access(Range, :begin, value), depth), encode(access(Range, :end, value), depth))
        when "Data"
          data_contents(value, depth)
        end
      end

      def hash_contents(value, depth)
        unknown if access(Hash, :size, value) > MAX_ITEMS
        unknown if access(Hash, :compare_by_identity?, value) || access(Hash, :default_proc, value)

        items = [encode(access(Hash, :default, value), depth)]
        access(Hash, :each_pair, value) do |key, item|
          klass = CLASS_OF.bind_call(key)
          unknown unless TYPES.include?(klass)
          unknown if (klass == String && !FROZEN.bind_call(key)) || (klass == Float && FLOAT_NAN.bind_call(key))

          ARRAY_PUSH.bind_call(items, token(encode(key, depth), encode(item, depth)))
        end
        FREEZE.bind_call(items)
      end

      def data_contents(value, depth)
        members = access(Data, :members, value)
        klass = CLASS_OF.bind_call(value)
        unknown if members.size > MAX_ITEMS || !members.all? do |name|
          method = method_for(klass, name)
          method && IDENTITY.bind_call(method.owner, klass) && method.source_location.nil? && method.original_name == name
        end

        FREEZE.bind_call(access(Data, :deconstruct, value).map { |item| encode(item, depth) })
      end

      def access(owner, name, value, *, &)
        PAYLOAD_ACCESSORS.fetch(owner).fetch(name).bind_call(value, *, &)
      end

      def token(*fields)
        FREEZE.bind_call(fields)
      end

      def unknown
        throw :ripr_unknown_value
      end
    end
    private_constant :Snapshot
  end

  # Observes application code, which can also run in a signal handler. Mutex#lock raises an error there, but try_lock works.
  class Lock
    def initialize
      @mutex = Mutex.new
    end

    def synchronize
      locked = @mutex.try_lock
      # A handler can interrupt the section that its own thread is in.
      until locked || @mutex.owned?
        Thread.pass
        locked = @mutex.try_lock
      end
      yield
    ensure
      @mutex.unlock if locked
    end
  end

  class Probe
    MAX_SAMPLES = 3

    def self.empty_snapshot
      { "reach" => {}, "infect" => {}, "samples" => {}, "evaluations" => {}, "load_reached" => [] }
    end

    # Sends each test ID once. Repeating it for every site makes hundreds of megabytes in a large suite.
    def self.pack(snapshot)
      ids = Hash.new { |numbers, id| numbers[id] = numbers.size }
      members = %w[reach infect].to_h { |key| [key, snapshot.fetch(key).transform_values { |tests| tests.map { |id| ids[id] } }] }
      snapshot.merge(members, "ids" => ids.keys)
    end

    def self.unpack(packed)
      ids = packed.fetch("ids")
      members = %w[reach infect].to_h { |key| [key, packed.fetch(key).transform_values { |numbers| ids.values_at(*numbers) }] }
      packed.except("ids").merge(members)
    end

    def self.merge(*snapshots)
      combine = lambda do |key|
        snapshots.each_with_object({}) { |snapshot, all| snapshot.fetch(key, {}).each { |id, items| (all[id] ||= []).concat(items) } }
      end
      lists = {}
      members = %w[reach infect].to_h do |key|
        [key, combine.call(key).transform_values { |ids| ids.uniq.then { |list| lists[list] ||= list } }]
      end
      samples = combine.call("samples").transform_values { |pairs| pairs.uniq.take(MAX_SAMPLES) }
      strings = combine.call("string_samples").to_h { |site, pairs| [site, pairs & samples.fetch(site, [])] }
      strings = strings.reject { |_site, pairs| pairs.empty? }
      merged = members.merge("samples" => samples, "load_reached" => snapshots.flat_map { |snapshot| snapshot.fetch("load_reached") }.uniq,
                             "evaluations" => snapshots.map { |snapshot| snapshot.fetch("evaluations") }.reduce(:merge))
      conditions = combine.call("conditions").transform_values(&:uniq)
      merged.merge({ "string_samples" => strings, "conditions" => conditions }.reject { |_key, entries| entries.empty? })
    end

    def initialize(site_table, samples: true)
      @site_table = site_table
      @record_samples = samples
      @reach = {}
      @infect = {}
      @samples = {}
      @string_samples = {}
      @evaluations = Hash.new(0)
      @conditions = {}
      @load_reached = {}
      @settled = {}
      @mutex = Lock.new
    end

    def reach(site)
      test = R.current_test
      @evaluations[test] += 1 if test
      return if test && (@settled[site].equal?(test) || !@site_table.key?(site))

      @mutex.synchronize do
        record_reach(site, test)
        record_infection(site, test) if test
      end
    end

    def observe_bin(site, left, right, original, pure = true, array_copy = false) # rubocop:disable Style/OptionalBooleanParameter
      variants = @site_table[site]
      test = R.current_test
      @evaluations[test] += 1 if test
      return if test && (@settled[site].equal?(test) || !variants)

      @mutex.synchronize do
        record_reach(site, test)
        safe_operands = nil
        intact = intact_classes(site, test)
        if variants && sampling?(site)
          safe_operands = Value.scalar?(left, intact) && Value.scalar?(right, intact)
          sample_operands(site, left, right) if safe_operands
        end
        return unless test

        variants.each_with_index do |id, index|
          next if @infect[id]&.key?(test)

          safe_operands = Value.scalar?(left, intact) && Value.scalar?(right, intact) if pure && safe_operands.nil?
          same = pure && begin
            if safe_operands
              Value.same_scalar?(original, yield(index + 1), intact)
            elsif array_copy
              Value.empty_array_copy?(left, right, original)
            end
          rescue StandardError
            false
          end
          record(@infect, id, test) unless same
        end
        @settled[site] = test if !sampling?(site) && variants.all? { |id| @infect[id]&.key?(test) }
      end
    end

    def observe_cond(site, value)
      reach(site)
      seen = @conditions[site]
      return if seen&.include?(value) || !@site_table.key?(site)

      @mutex.synchronize { @conditions[site] = [*@conditions[site], value].uniq }
    end

    def observe_ret(site, value)
      test = R.current_test
      @evaluations[test] += 1 if test
      return if test && (@settled[site].equal?(test) || !@site_table.key?(site))

      @mutex.synchronize do
        record_reach(site, test)
        record_infection(site, test) if test && Value.class_of(value) != NilClass
      end
    end

    def snapshot
      @mutex.synchronize do
        data = { "reach" => @reach.transform_values(&:keys), "infect" => @infect.transform_values(&:keys),
                 "samples" => @samples.transform_values { |pairs| pairs.map(&:dup) }, "load_reached" => @load_reached.keys,
                 "evaluations" => @evaluations.dup }
        data["conditions"] = @conditions.dup unless @conditions.empty?
        data["string_samples"] = @string_samples.transform_values { |pairs| pairs.map(&:dup) } unless @string_samples.empty?
        data
      end
    end

    private

    def sampling?(site)
      @record_samples && (@samples[site]&.size || 0) < MAX_SAMPLES
    end

    # Core operators are checked once for each test and site.
    def intact_classes(site, test)
      return {} unless test

      unless @intact_test.equal?(test)
        @intact = {}
        @intact_test = test
      end
      @intact[site] ||= {}.compare_by_identity
    end

    def record_reach(site, test)
      if test
        record(@reach, site, test)
      else
        @load_reached[site] = true
      end
    end

    def record_infection(site, test)
      @site_table.fetch(site).each { |id| record(@infect, id, test) }
      @settled[site] = test
    end

    def record(table, key, test)
      (table[key] ||= {})[test] = true
    end

    def sample_operands(site, left, right)
      pairs = (@samples[site] ||= [])
      pair = [Value::FREEZE.bind_call(Value.sample(left)), Value::FREEZE.bind_call(Value.sample(right))]
      pairs << pair unless pairs.include?(pair)
      return if @string_samples[site]&.include?(pair)
      return unless Value.string_sample?(left, pair.first) && Value.string_sample?(right, pair.last)

      (@string_samples[site] ||= []) << pair
    end
  end

  module R
    class << self
      attr_accessor :probe

      # The methods that ran in this process, and in its parent before the fork. Loading can run methods too, so nothing clears it.
      def entered
        @entered ||= {}
      end

      def enter(method)
        (@entered ||= {})[method] = true
      end

      def configure(site_table, samples: true)
        reset
        @site_table = site_table
        @samples = samples
      end

      def reset
        # Comparing a string with nil calls nil.respond_to?, which is slow and which tests can mock.
        @active_site = ""
        @active_variant = 0
        @active_reach = nil
        @limits = nil
        @probe = nil
        @return_observer = nil
        self.current_test = nil
      end

      # The CPU time of the processes that this process started and that ended. A test that increases it started a process.
      def child_time
        times = Process.times
        times.cutime + times.cstime
      end

      def current_test
        Thread.current.thread_variable_get(:ripr_current_test)
      end

      def current_test=(test)
        @remaining = test && @limits&.call(test)
        Thread.current.thread_variable_set(:ripr_current_test, test)
      end

      # Calls runaway once a test evaluates more instrumented expressions than limits allows for its ID.
      def activate(site, variant, reached_tests = nil, limits: nil, &runaway)
        @active_site = site
        @active_reach = reached_tests
        @active_variant = variant
        @limits = limits
        @runaway = runaway
      end

      def with_return_observer(observer)
        previous = @return_observer
        @return_observer = observer
        yield
      ensure
        @return_observer = previous
      end

      def bin(site, left, right, pure = true, array_copy = false) # rubocop:disable Style/OptionalBooleanParameter
        if (probe = @probe)
          array_copy = array_copy && pure && Value.array_copy_operands?(left, right)
          original = begin
            yield(left, right, 0)
          rescue Exception # rubocop:disable Lint/RescueException -- Record caught test exceptions without changing their propagation.
            probe.reach(site)
            raise
          end
          probe.observe_bin(site, left, right, original, pure, array_copy) { |variant| yield(left, right, variant) }
          original
        else
          spend
          return yield(left, right, 0) unless site == @active_site

          hit
          yield(left, right, @active_variant)
        end
      end

      # A literal has at most three variants. A splat would allocate an array at every evaluation.
      def lit(site, original, first = nil, second = nil, third = nil)
        @probe&.reach(site)
        spend
        return original unless site == @active_site

        hit
        case @active_variant
        when 0 then original
        when 1 then first
        when 2 then second
        else third
        end
      end

      def cond(site, value)
        @probe&.observe_cond(site, value)
        spend
        return value unless site == @active_site

        hit
        !value
      end

      def ret(site, value)
        @probe&.observe_ret(site, value)
        spend
        result = if site == @active_site
                   hit
                   nil
                 else
                   value
                 end
        @return_observer&.call(site, result)
        result
      end

      def on?(site)
        @probe&.reach(site)
        spend
        return false unless site == @active_site

        hit
        true
      end

      private

      def hit
        @active_reach[current_test] = true if @active_reach
      end

      def spend
        return unless @remaining

        @remaining -= 1
        @remaining = @runaway.call if @remaining.negative?
      end
    end
  end
end
