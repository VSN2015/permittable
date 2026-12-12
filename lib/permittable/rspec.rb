require "permittable"

module Permittable
  # RSpec matchers for asserting on declared contracts — the testing
  # counterpart of "a contract is data": the matcher reads the same frozen
  # rule the validator enforces, so a contract can be specified without
  # dispatching a single request.
  #
  #   # spec_helper.rb (matchers auto-include when RSpec is defined)
  #   require "permittable/rspec"
  #
  #   expect(UsersController).to permit_param(:age)
  #     .for_action(:create).as(:integer).within(18..120)
  #   expect(UsersController).to permit_param("address.zip").as(:string).optional
  #   expect(UsersController).not_to permit_param(:admin).for_action(:create)
  #
  # The negated form asserts that the contract does not declare the param,
  # and takes no qualifiers: `not_to permit_param(:admin).required` would
  # pass both when :admin is undeclared and when it is declared optional,
  # which is a false positive in exactly the assertion most likely to guard
  # a security property. It raises instead, and names the positive form to
  # write. It reads the contract, not the runtime mode: under a rule in
  # monitor mode, permitted_params hands back undeclared keys regardless.
  #
  # `for_action` picks the rule exactly like a request would
  # (`permit_rule_for`); it may be omitted only when the controller declares
  # a single contract, so an ambiguous expectation fails loudly instead of
  # silently checking the wrong rule.
  module Matchers
    def permit_param(path)
      PermitParamMatcher.new(path)
    end

    # What the contract DOES with a payload, as opposed to what it declares.
    #
    #   expect(UsersController).to accept_params(user: { name: "Jo" })
    #     .for_action(:create).returning("name" => "Jo", "plan" => "free")
    #
    #   expect(UsersController).to reject_params(user: {})
    #     .for_action(:create).with_violation("user.name", :missing)
    #
    # No request is dispatched: the rule is run against the payload directly,
    # so these work on a controller class, a controller instance, or a
    # standalone Permittable::Contract.
    def accept_params(params)
      ParamsBehaviourMatcher.new(params, expect_accepted: true)
    end

    def reject_params(params)
      ParamsBehaviourMatcher.new(params, expect_accepted: false)
    end

    class PermitParamMatcher
      OPTION_LABELS = { in: "in:", format: "format:", length: "length:", default: "default:" }.freeze
      # One path segment: a name plus any [n] indexes (the runtime's form).
      SEGMENT = /\A([^\[\]]+)((?:\[\d+\])*)\z/

      def initialize(path)
        @path = path.to_s
        @segments = path_segments!(@path)
        @action = nil
        @expected = {}
      end

      # -- chains -----------------------------------------------------------

      def for_action(action)
        @action = action.to_s
        self
      end

      def as(type)
        @expected[:type] = type.to_sym
        self
      end

      def as_array(of: nil)
        @expected[:array] = true
        @expected[:of] = of.to_sym if of
        self
      end

      def required
        @expected[:required] = true
        self
      end

      def optional
        @expected[:required] = false
        self
      end

      def within(allowed)
        @expected[:in] = allowed
        self
      end

      def matching(regexp)
        # `format: "email"` names a preset exactly as `format: :email` does
        # (see resolve_format!), so the matcher reads a String the same way;
        # as a Symbol it also reports the preset the same way in a failure.
        @expected[:format] = regexp.is_a?(String) ? regexp.to_sym : regexp
        self
      end

      def with_length(spec)
        @expected[:length] = spec
        self
      end

      def with_default(value)
        @expected[:default] = value
        self
      end

      def virtual
        @expected[:virtual] = true
        self
      end

      def sensitive
        @expected[:sensitive] = true
        self
      end

      def nullable
        @expected[:nullable] = true
        self
      end

      # -- RSpec protocol ---------------------------------------------------

      def matches?(subject)
        @subject = resolve_subject(subject)
        case locate
        when :declared then @mismatches = collect_mismatches(@field)
        when :opaque then @mismatches = @expected.empty? ? [] : [opaque_qualifier_mismatch]
        else return false
        end
        @mismatches.empty?
      end

      # Negation is only unambiguous without qualifiers ("not declared"),
      # and only meaningful against a rule that exists: a mistyped
      # `for_action(:craete)` with no catch-all rule resolves to no rule,
      # which declares nothing, so a lenient not_to would pass for any param
      # whatsoever. (With a catch-all it resolves there, as a request
      # would, and is checked against that rule.) The subject is
      # resolved first so a wrong subject is the error reported.
      def does_not_match?(subject) # rubocop:disable Naming/PredicatePrefix -- the RSpec protocol name
        @subject = resolve_subject(subject)
        raise ArgumentError, negated_qualifier_message unless @expected.empty?

        %i[undeclared too_deep misindexed].include?(locate)
      end

      def failure_message
        subject = "expected #{subject_name} to permit #{path_label}#{action_label}, but"
        case @status
        when :no_rule then "#{subject} it #{@problem}"
        when :root_prefixed then "#{subject} #{root_prefix_hint}"
        when :misindexed then "#{subject} #{misindexed_reason}"
        when :too_deep
          "#{subject} it is deeper than the opaque :json field #{label_for(@opaque[:path])} allows " \
          "(max_depth: #{@opaque[:field][:max_depth]})"
        when :undeclared
          "#{subject} it is not declared (declared: #{(@missing_among || []).map { |f| f[:name] }.join(', ')})"
        else "#{subject}:\n  #{@mismatches.join("\n  ")}"
        end
      end

      def failure_message_when_negated
        subject = "expected #{subject_name} not to permit #{path_label}#{action_label}, but"
        case @status
        when :no_rule then "#{subject} it #{@problem}, so there is no rule to check the param against"
        when :opaque
          "#{subject} it is inside the opaque :json field #{label_for(@opaque[:path])}, which lets any nested key through"
        when :root_prefixed then "#{subject} #{root_prefix_hint} — which the contract lets through"
        else "#{subject} the contract declares it"
        end
      end

      def description
        label = "permit #{path_label}"
        label += " (for ##{@action})" if @action
        label += " #{descriptors.join(', ')}" unless descriptors.empty?
        label
      end

      def supports_block_expectations?
        false
      end

      private

      # A controller CLASS carries the contract registry; an instance (a
      # controller spec's `controller` / `subject`) resolves through its
      # class. Anything answering permit_rule_for itself is used as-is.
      def resolve_subject(subject)
        return subject if subject.respond_to?(:permit_rule_for)
        return subject.class if subject.class.respond_to?(:permit_rule_for)

        raise ArgumentError, "#{LABEL}: the subject of permit_param must include Permittable (got #{subject.inspect})"
      end

      # The one lookup both directions share. Sets @status to :no_rule,
      # :declared, :opaque (the path runs into a :json field, which accepts
      # any nested key without declaring it), :too_deep (it runs into one
      # deeper than its max_depth: allows), :misindexed (it puts an [n] on
      # a field the runtime refuses an Array for, or a second one on an
      # array), :root_prefixed (the path starts with the rule's root: and
      # resolves without it), or :undeclared.
      # Every per-run ivar is reset first: a matcher object can be reused
      # on another subject, and must not answer from the previous run.
      def locate
        @rule = @field = @opaque = @misindexed = @problem = @missing_among = nil
        @mismatches = []
        @rule = resolve_rule(@subject)
        return @status = :no_rule unless @rule

        @field = resolve_field(@rule[:fields], @segments)
        @status = if @field then :declared
                  elsif @misindexed then :misindexed
                  elsif @opaque then opaque_within_depth? ? :opaque : :too_deep
                  elsif root_prefixed? then :root_prefixed
                  else :undeclared
                  end
      end

      def resolve_rule(subject)
        return resolve_rule_for_action(subject) if @action

        contracts = subject.permittable_contracts
        case contracts.length
        when 0 then record_problem("declares no contracts")
        when 1 then contracts.first
        else
          raise ArgumentError, "#{LABEL}: #{subject_name} declares #{contracts.length} contracts — " \
                               "disambiguate with permit_param(...).for_action(:action)"
        end
      end

      def resolve_rule_for_action(subject)
        subject.permit_rule_for(@action) || record_problem("has no contract covering ##{@action}")
      end

      def record_problem(problem)
        @problem = problem
        nil
      end

      # Walks a dotted path through nested blocks and array-of-hash blocks
      # alike, since both carry their sub-fields under :fields. A :json
      # field is opaque: it has no :fields, yet lets any nested key through,
      # so a path running past one is recorded rather than called missing,
      # along with how many container levels the rest of the path needs.
      # An [n] on a declared field is held to the field's shape on the way.
      def resolve_field(fields, segments, depth = 0)
        name = segments[depth][:name].to_sym
        field = fields.find { |f| f[:name] == name }
        if field.nil?
          @missing_among = fields
          return nil
        end
        if segments[depth][:indexes] > index_levels(field)
          @misindexed = { path: field_path(segments, depth), field: field }
          return nil
        end
        return field if depth == segments.length - 1

        if field[:kind] == :json
          @opaque = { path: field_path(segments, depth), field: field, steps: steps_below(segments, depth) }
          return nil
        end

        resolve_field(field[:fields] || [], segments, depth + 1)
      end

      def field_path(segments, depth)
        segments.take(depth + 1).map { |seg| seg[:name] }.join(".")
      end

      # How many [n] the runtime takes on a field's own segment. An array
      # is one level deep (`of:` a scalar type, or with a block of hashes;
      # the DSL has no array of arrays), and every other field refuses an
      # Array as invalid_type, a :json field included: it takes a Hash.
      # Below a :json field the path is opaque, [n] and all.
      def index_levels(field)
        field[:kind] == :array ? 1 : 0
      end

      def misindexed_reason
        field = @misindexed[:field]
        label = label_for(@misindexed[:path])
        case field[:kind]
        when :array then "#{label} is an array of #{field[:fields] ? 'hashes' : ":#{field[:of]}"}, not an array of arrays"
        when :nested then "#{label} is a nested hash, not an array"
        when :json then "#{label} is an opaque :json field, which takes a Hash, not an array"
        else "#{label} is a :#{field[:type]} field, not an array"
        end
      end

      # Each key or [n] step past the :json field descends into one more
      # container — the same count the runtime's max_depth: check makes,
      # where the field's own Hash is the first level and arrays count too.
      def steps_below(segments, depth)
        (segments.length - depth - 1) + segments.drop(depth).sum { |seg| seg[:indexes] }
      end

      def opaque_within_depth?
        limit = @opaque[:field][:max_depth]
        limit.nil? || @opaque[:steps] <= limit
      end

      # Paths are relative to root:, so "user.email" under `root: :user`
      # names params[:user][:user][:email]. When dropping the prefix would
      # resolve (to a declared field, or into an opaque :json one within its
      # max_depth:), that is almost certainly what was meant — and silently
      # passing a negated expectation on it would be a false pass.
      def root_prefixed?
        root = @rule[:root]
        return false unless root && @segments.length > 1 && @segments.first[:name] == root.to_s

        missing_among = @missing_among
        found = resolve_field(@rule[:fields], @segments.drop(1)) || (@opaque && opaque_within_depth?)
        @missing_among = missing_among
        @opaque = @misindexed = nil
        found ? true : false
      end

      def root_prefix_hint
        relative = @segments.drop(1).map { |seg| seg[:raw] }.join(".")
        "paths are relative to root: :#{@rule[:root]}, so write permit_param(#{label_for(relative)})"
      end

      def opaque_qualifier_mismatch
        "it is inside the opaque :json field #{label_for(@opaque[:path])}, which declares nothing about its keys — " \
          "assert qualifiers on #{label_for(@opaque[:path])} itself"
      end

      # Accepts the runtime's own path form too — violation details say
      # "line_items[0].sku" — so a path copied from one resolves. The [n]
      # indexes are not walked: each must land on an array field (see
      # index_levels), except below a :json field, where they count only
      # as depth.
      def path_segments!(path)
        raws = path.split(".", -1)
        matches = raws.map { |raw| SEGMENT.match(raw) }
        if raws.empty? || matches.any?(&:nil?)
          raise ArgumentError, "#{LABEL}: permit_param needs a param name or a dotted path like " \
                               "\"address.zip\" or \"line_items[0].sku\" (got #{path.inspect})"
        end

        raws.zip(matches).map { |raw, m| { name: m[1], indexes: m[2].count("["), raw: raw } }
      end

      def collect_mismatches(field)
        @expected.filter_map { |key, value| check_mismatch(field, key, value) }
      end

      def check_mismatch(field, key, value)
        case key
        when :type then type_mismatch(field, value)
        when :array then "expected an array field, but it is declared with `#{field[:kind]}`" unless field[:kind] == :array
        when :of then of_mismatch(field, value)
        when :required then required_mismatch(field, value)
        when :format then format_mismatch(field, value)
        # Compared cast, but reported as written.
        when :default then default_mismatch(field, value)
        when :in then option_mismatch(field, :in, value) unless field.key?(:in) && same_in?(field[:in], cast_in(field, value))
        when :virtual, :sensitive, :nullable then "expected the field to be #{key}, but it is not" unless field[key]
        else option_mismatch(field, key, value)
        end
      end

      # A non-array field is already reported by the :array check that
      # as_array always chains alongside :of, so this stays silent for it;
      # an array of hashes has sub-fields rather than an element type.
      def of_mismatch(field, type)
        return if field[:kind] != :array || field[:of] == type
        return "expected an array of :#{type}, but :#{field[:name]} is an array of hashes" if field[:fields]

        "expected an array of :#{type}, but it is of: :#{field[:of]}"
      end

      def type_mismatch(field, type)
        if field[:kind] == :array && field[:fields]
          "expected type :#{type}, but :#{field[:name]} is an array of hashes — assert it with as_array"
        elsif field[:kind] == :array
          "expected type :#{type}, but :#{field[:name]} is an array — assert it with as_array(of: ...)"
        elsif field[:kind] == :nested
          "expected type :#{type}, but :#{field[:name]} is a nested hash"
        elsif field[:type] != type
          "expected type #{type.inspect}, but the contract declares #{field[:type].inspect}"
        end
      end

      def required_mismatch(field, required)
        actual = field[:required] ? "required" : "optional"
        expected = required ? "required" : "optional"
        "expected the field to be #{expected}, but it is #{actual}" unless actual == expected
      end

      # `matching(:email)` (or `matching("email")`, normalized to a Symbol by
      # `matching`) asserts the preset by name, `matching(/re/)` the Regexp
      # itself.
      def format_mismatch(field, expected)
        return option_mismatch(field, :format, expected) unless expected.is_a?(Symbol)
        return if field[:format_name] == expected

        "expected format: :#{expected}, but the contract #{declared_format(field)}"
      end

      def default_mismatch(field, expected)
        option_mismatch(field, :default, expected) unless field.key?(:default) && same_default?(field, expected)
      end

      # A :json default is stored as authored, but the action reads it as
      # a HashWithIndifferentAccess, String-keyed all the way down. The
      # declaration's spelling, `with_default(theme: "dark")`, and the
      # action's, `with_default("theme" => "dark")`, name the same default,
      # so both sides are read that way before comparing.
      def same_default?(field, expected)
        declared = field[:default]
        if field[:kind] == :json && declared.is_a?(Hash) && expected.is_a?(Hash)
          ActiveSupport::HashWithIndifferentAccess.new(declared) == ActiveSupport::HashWithIndifferentAccess.new(expected)
        else
          declared == cast_default(field, expected)
        end
      end

      # A contract stores its `default:` as the field reads it — cast,
      # normalized, and for an array read by the request walker — so
      # `with_default("18")` on an :integer, the declaration repeated as
      # written, is read the same way before comparing, by the same code. A
      # value that does not read cleanly is compared as given, and the
      # failure shows both sides.
      #
      # A field declaring `transform:` stores its default AS AUTHORED instead
      # (see validate_authored_value!/validate_array_authored_value!), so
      # `expected` is compared bare, not cast — the matcher would otherwise
      # compare a cast value against an uncast stored one and never match.
      # A :json default is the exception: it is always stored as the walker
      # reads the hash (indifferent, and never cast), so `expected` is read
      # the same way, and `{ theme: "dark" }` matches `{ "theme" => "dark" }`.
      def cast_default(field, expected)
        return cast_json_default(field, expected) if field[:kind] == :json
        return expected if field[:transform]

        case field[:kind]
        when :scalar
          # Copied first, like a request's String, so a mutating `normalize:`
          # proc cannot rewrite the spec's own literal (the same reason
          # validate_authored_value! copies before normalizing).
          own = expected.is_a?(String) ? expected.dup : expected
          normalized = Coercion.apply_normalize(field[:normalize], own)
          # Absent on a nullable field is the nil a contract stores for it.
          return nil if field[:nullable] && Coercion.absent_value?(normalized)

          status, value = Coercion.cast(field[:type], normalized)
          status == :ok ? value : expected
        when :array
          return expected unless expected.is_a?(Array)

          value, violations = AuthoredValues.read_array(field, expected)
          violations.empty? ? value : expected
        else expected
        end
      end

      def cast_json_default(field, expected)
        # Absent on a nullable field is the nil a contract stores for it.
        return nil if field[:nullable] && Coercion.absent_value?(expected)
        return expected unless expected.is_a?(Hash)

        status, value = AuthoredValues.read_json(field, expected)
        status == :ok ? value : expected
      end

      # A contract stores an `in:` list cast by the field's type, so
      # `within(%i[draft published])` — the declaration repeated as written —
      # is read the same way before comparing, by the same two functions the
      # contract uses: what counts as a list (a Hash as its keys), then the
      # cast. Anything that is not a list, or does not cast, is compared as
      # given — a Range and a host's own allowlist are stored as given too.
      def cast_in(field, expected)
        members = field[:kind] == :scalar && Coercion.in_list(expected)
        return expected unless members

        status, cast = Coercion.cast_in_members(field[:type], members, nullable: field[:nullable])
        status == :ok ? cast : expected
      end

      # A list's order and container say nothing about what it allows:
      # `in: Post.statuses` is stored as a Set, and `within(%w[draft
      # published])` names exactly its values.
      def same_in?(declared, expected)
        lists = [declared, expected].all? { |list| list.is_a?(Array) || list.is_a?(Set) }
        lists ? declared.to_set == expected.to_set : declared == expected
      end

      def declared_format(field)
        return "declares format: :#{field[:format_name]}" if field[:format_name]
        return "declares format: #{field[:format].inspect}" if field[:format]

        "does not declare format:"
      end

      def option_mismatch(field, key, value)
        return if field.key?(key) && field[key] == value

        label = OPTION_LABELS.fetch(key)
        declared = field.key?(key) ? "declares #{label} #{field[key].inspect}" : "does not declare #{label}"
        "expected #{label} #{value.inspect}, but the contract #{declared}"
      end

      def negated_qualifier_message
        "#{LABEL}: `not_to #{call_label}` cannot take qualifiers (here: #{descriptors.join(', ')}) — " \
          "negating one is ambiguous, since it would pass both when #{path_label} is not declared and " \
          "when it is declared differently. Assert what the contract does declare with " \
          "the positive form, e.g. #{positive_example}, or drop the qualifiers to assert that " \
          "#{path_label} is not declared at all."
      end

      # required/optional is the one qualifier with an obvious opposite;
      # for any other the declared value is not known until the rule is
      # read, so the example stays generic rather than guessing it.
      def positive_example
        case @expected
        when { required: true } then "`to #{call_label}.optional`"
        when { required: false } then "`to #{call_label}.required`"
        else "`to #{call_label}` chained with the qualifiers it should have"
        end
      end

      def call_label
        "permit_param(#{path_label})#{".for_action(:#{@action})" if @action}"
      end

      def descriptors
        @expected.filter_map { |key, value| describe_check(key, value) }
      end

      def describe_check(key, value)
        case key
        when :type then "as :#{value}"
        when :array then "as an array"
        when :of then "of :#{value}"
        when :required then value ? "required" : "optional"
        when :virtual, :sensitive, :nullable then key.to_s
        else "#{OPTION_LABELS.fetch(key)} #{value.inspect}"
        end
      end

      # An anonymous controller class has no name, and a Contract instance
      # never does, so the fallback names the kind of subject it is.
      def subject_name
        (@subject.respond_to?(:name) && @subject.name) ||
          (@subject.is_a?(Permittable::Contract) ? "the contract" : "the controller")
      end

      def path_label
        label_for(@path)
      end

      def label_for(path)
        path.include?(".") ? path.inspect : ":#{path}"
      end

      def action_label
        @action ? " for ##{@action}" : ""
      end
    end

    # Runs a declared contract against a payload and asserts on the outcome —
    # the behavioural counterpart to PermitParamMatcher, which asserts on the
    # declaration. Shares its subject and rule resolution, so `for_action` picks
    # the rule exactly as a request would and ambiguity fails loudly.
    class ParamsBehaviourMatcher
      def initialize(params, expect_accepted:)
        @params = params
        @expect_accepted = expect_accepted
        @expected_violations = []
        @action = nil
      end

      # -- chains -------------------------------------------------------------

      def for_action(action)
        @action = action.to_s
        self
      end

      # accept_params only: assert the cast, defaulted, transformed output.
      # Refused on reject_params rather than ignored: rejected_ok? never
      # reads it, so the chain would pass while its description claims an
      # assertion that was never made.
      def returning(hash)
        unless @expect_accepted
          raise ArgumentError, "#{LABEL}: `returning` belongs to accept_params, not reject_params — " \
                               "a rejected payload returns nothing to compare"
        end

        @returning = hash
        self
      end

      # reject_params only: assert a particular violation is among those
      # recorded. Repeatable; the code is optional. Refused on accept_params
      # for the same reason returning is on reject_params.
      def with_violation(param, code = nil)
        if @expect_accepted
          raise ArgumentError, "#{LABEL}: `with_violation` belongs to reject_params, not accept_params — " \
                               "an accepted payload has no violations"
        end

        @expected_violations << { param: param.to_s, code: code&.to_s }
        self
      end

      # -- RSpec protocol -----------------------------------------------------

      def matches?(subject)
        rule = locate(subject)
        return false unless rule

        @violations, @result = run(rule)
        @expect_accepted ? accepted_ok? : rejected_ok?
      end

      # Defined explicitly rather than left to RSpec's `!matches?`: an
      # unresolved rule makes matches? false, which a negation would read
      # as a pass — `not_to accept_params(...).for_action(:craete)` passing
      # on a typo, or on a controller that declares nothing at all. A
      # qualifier is refused for the same reason permit_param refuses one:
      # `not_to ...returning(x)` would pass both on a rejection and on an
      # acceptance returning anything else.
      def does_not_match?(subject) # rubocop:disable Naming/PredicatePrefix -- the RSpec protocol name
        raise ArgumentError, negated_qualifier_message(subject) if @returning || !@expected_violations.empty?

        rule = locate(subject)
        return false unless rule

        @violations, @result = run(rule)
        @expect_accepted ? !accepted_ok? : !rejected_ok?
      end

      def failure_message
        return "expected #{subject_name} to #{description}, but it #{@problem}" if @problem

        if @expect_accepted
          return "expected #{subject_name} to #{description}, but it rejected them: #{summary(@violations)}" unless @violations.empty?

          "expected #{subject_name} to #{description}, but it accepted them but returned " \
            "#{printable(@result.to_h)}#{differs_note}"
        else
          if @violations.empty?
            return "expected #{subject_name} to #{description}, but it accepted them, returning #{printable(@result.to_h)}"
          end

          "expected #{subject_name} to #{description}, but the violations were: #{summary(@violations)}"
        end
      end

      def failure_message_when_negated
        verb = @expect_accepted ? "accept" : "reject"
        return "expected #{subject_name} not to #{verb} those params#{action_label}, but it #{@problem}" if @problem

        "expected #{subject_name} not to #{verb} those params#{action_label}, but it did"
      end

      # The root a scoped filter_parameters entry needs comes from the subject,
      # which a matcher only learns in matches?. Before any run there is none to
      # resolve, so a description read then prints through the shallow filter
      # (RSpec builds a one-liner's name after the run, so it is not affected).
      def description
        label = @expect_accepted ? "accept those params" : "reject those params"
        label += action_label
        label += " with #{summary(@expected_violations)}" unless @expected_violations.empty?
        label += " returning #{printable(@returning)}" if @returning
        label
      end

      def supports_block_expectations?
        false
      end

      private

      # Resolves the subject and its rule, resetting every per-run ivar
      # first so a matcher object reused across examples (or re-chained
      # with another for_action) never reports a previous run's problem.
      def locate(subject)
        @problem = @violations = @result = @root = nil
        @subject = resolve_subject(subject)
        rule = resolve_rule
        @root = rule[:root] if rule
        rule
      end

      def negated_qualifier_message(subject = nil)
        # Raised before the rule is located, so the root a scoped filter
        # needs is looked up here, best effort: a subject or an ambiguity
        # that locate would refuse (a BasicObject answers no respond_to?) is not
        # this message's to report, and leaves the filter unscoped (the
        # shallow one) rather than masking the qualifier error.
        begin
          locate(subject) if subject
        rescue StandardError
          @root = nil
        end
        call = @expect_accepted ? "accept_params" : "reject_params"
        qualifiers = []
        qualifiers << "returning #{printable(@returning)}" if @returning
        qualifiers << "with_violation #{summary(@expected_violations)}" unless @expected_violations.empty?
        "#{LABEL}: `not_to #{call}(...)` cannot take qualifiers (here: #{qualifiers.join(', ')}) — " \
          "negating one is ambiguous, since it would pass both when the params are " \
          "#{@expect_accepted ? 'rejected' : 'accepted'} and when they are #{@expect_accepted ? 'accepted' : 'rejected'} " \
          "differently. Assert the outcome with the positive form " \
          "(#{@expect_accepted ? 'reject_params' : 'accept_params'}(...), or #{call}(...) with the qualifier), " \
          "or drop the qualifier to assert only that the params are not #{@expect_accepted ? 'accepted' : 'rejected'}."
      end

      def accepted_ok?
        return false unless @violations.empty?

        @returning.nil? || same_value?(@result.to_h, ActiveSupport::HashWithIndifferentAccess.new(@returning).to_h)
      end

      # Equal AND of the same type: `30 == 30.0` and `10 == BigDecimal("10")`
      # (BigDecimal#eql? is ==, too), so a value the contract cast to the
      # wrong type matched. Hashes and Arrays are walked, so a nested one is
      # held to it as well; a Time, DateTime or TimeWithZone is compared as an
      # instant; everything else is eql?.
      def same_value?(expected, actual)
        case expected
        when Hash
          actual.is_a?(Hash) && expected.size == actual.size &&
            expected.all? { |key, value| actual.key?(key) && same_value?(value, actual[key]) }
        when Array
          actual.is_a?(Array) && expected.size == actual.size &&
            expected.each_index.all? { |i| same_value?(expected[i], actual[i]) }
        when Numeric
          expected.instance_of?(actual.class) && expected == actual
        when Date, Time, ActiveSupport::TimeWithZone
          # A DateTime, a Time and a TimeWithZone are one kind (the same
          # instant, any spelling); a Date, which has no time of day, is not.
          temporal_kind(expected) == temporal_kind(actual) && expected == actual
        else
          expected.eql?(actual)
        end
      end

      def temporal_kind(value)
        case value
        when DateTime, Time, ActiveSupport::TimeWithZone then :moment
        when Date then :day
        end
      end

      def rejected_ok?
        return false if @violations.empty?

        @expected_violations.all? do |expected|
          @violations.any? do |actual|
            actual[:param] == expected[:param] && (expected[:code].nil? || actual[:code] == expected[:code])
          end
        end
      end

      # A throwaway host carrying just this rule, forced to :enforce. The
      # question these matchers answer is what the CONTRACT says, not what the
      # current rollout mode does with it — so a monitor-mode rule still reports
      # its violations here.
      #
      # The host is a bare `include Permittable` class rather than a subclass
      # of @subject's own class: @subject may be a real controller, and
      # instantiating one outside the framework's own dispatch (no request,
      # no response, whatever else its own before_actions assume) is not
      # safe in general.
      #
      # A standalone Permittable::Contract needs no stand-in: it always
      # enforces, and #call is what its callers run, so the matcher runs
      # exactly that — its input handling, its host's overrides (no
      # router-key exemption from unknown:, its instrumentation label) and
      # anything #call grows later. A stand-in skipped Contract's
      # normalize_input: an Array or a String, which #call refuses with
      # ArgumentError, read as {} here, so accept_params passed on an
      # all-optional contract and reject_params(...).with_violation(:missing)
      # on a required one.
      #
      # A controller's own CSRF parameter name is mirrored onto the host too
      # (mirror_csrf_key), since the unknown: check reads it off the live
      # controller.
      def run(rule)
        return run_contract if @subject.is_a?(Permittable::Contract)

        host = Class.new do
          include Permittable

          attr_accessor :params
        end
        action = @action || rule[:actions].first || "call"
        label_instrumentation(host, action)
        mirror_csrf_key(host)
        host.permittable_contracts = [rule.merge(mode: :enforce).freeze]
        instance = host.new
        instance.params = request_params
        violations = instance.permittable_violations(action)
        result = violations.empty? ? instance.permitted_params(action) : nil
        [violations, result]
      end

      # A rejection instruments invalid_parameters.permittable exactly as a
      # request would. The host is anonymous, so without this the payload
      # carried controller: nil, action: nil — a subscriber following the
      # README's shape (`payload[:controller].tr("/", ".")`) raised out of
      # the matcher. Label it the way the subject itself would: a
      # controller by its path (or name, or "the contract" when anonymous —
      # an anonymous controller's controller_path is nil), a Contract as
      # Contract#call does.
      def label_instrumentation(host, action)
        label = if @subject.is_a?(Permittable::Contract) then "Permittable::Contract"
                elsif @subject.respond_to?(:controller_path) then @subject.controller_path || subject_name
                else subject_name
                end
        host.define_method(:permittable_controller_name) { label }
        host.define_method(:permittable_action_name) { action }
      end

      # What a controller reads as `params`: the payload after the
      # normalization every request goes through, ActionDispatch's Utils.
      # Under the default perform_deep_munge it removes nil
      # from every array, so a JSON `{"tags": ["a", null]}` reaches the
      # contract as ["a"], and `length:` never counts the null. Handing the
      # raw payload over made reject_params(tags: ["a", nil]) pass for a
      # request that is a 200. An app that turned perform_deep_munge off
      # still sees the null, because the setting is read, not assumed.
      # A copy goes in: the normalizer rewrites arrays in place, and the
      # payload belongs to the spec. The copy stringifies Symbol keys, which
      # the normalizer's HashWithIndifferentAccess does anyway but only after
      # it has read a Symbol :tempfile key as an upload, a key a request
      # (String keys only) never has, and Symbol values (see copy_payload).
      # A Parameters payload is unwrapped first so it is normalized like the
      # Hash it wraps. Without actionpack's request code only the normalizer
      # is skipped; the copy (and its Symbol stringifying) still happens.
      def request_params
        payload = copy_payload(@params.respond_to?(:to_unsafe_h) ? @params.to_unsafe_h : @params)
        utils = request_utils
        utils ? utils.normalize_encode_params(payload) : payload
      end

      # Rails main moved the class from ActionDispatch::Request::Utils to
      # ActionDispatch::Http::Utils. nil when actionpack's request code is not
      # loaded (a non-Rails stand-in controller, or a bare ActionDispatch module
      # that something else namespaced): there is nothing to normalize with, and
      # nothing was renamed. Once ActionDispatch::Request exists, a rename this
      # does not know raises instead of silently skipping the normalization,
      # which would bring the false greens back.
      def request_utils
        if defined?(ActionDispatch::Http::Utils) then ActionDispatch::Http::Utils
        elsif defined?(ActionDispatch::Request::Utils) then ActionDispatch::Request::Utils
        elsif defined?(ActionDispatch::Request)
          raise "Permittable's matchers cannot find Rails' parameter normalizer: neither " \
                "ActionDispatch::Http::Utils nor ActionDispatch::Request::Utils is defined"
        end
      end

      # Symbol keys become Strings, and so do Symbol values: a request carries
      # every scalar as a String (or a JSON number, boolean or null), never a
      # Symbol, so `status: :active` is the "active" the contract would read.
      def copy_payload(value)
        case value
        when Hash then value.to_h { |key, item| [key.is_a?(Symbol) ? key.to_s : key, copy_payload(item)] }
        when Array then value.map { |item| copy_payload(item) }
        when Symbol then value.to_s
        else value
        end
      end

      def run_contract
        result = @subject.call(@params)
        [result.violations, result.params]
      end

      # A controller exempts its configured CSRF parameter from unknown:
      # :error (permittable_configured_csrf_key, which asks the live
      # controller for `request_forgery_protection_token`). The bare host has
      # no such method, so without this the matcher reported the app's
      # renamed token (`self.request_forgery_protection_token = :csrf_token`)
      # as unknown while the same POST is a 200 at runtime. The setting is
      # class-level, so it is read off the subject class and answered from
      # the host. A standalone Contract has no such method and keeps
      # exempting nothing, like Contract#call.
      #
      # Route path parameters cannot be mirrored the same way: the matcher
      # has no route to read them from (see the README).
      def mirror_csrf_key(host)
        return unless @subject.respond_to?(:request_forgery_protection_token)

        token = @subject.request_forgery_protection_token
        key = token && token.to_s
        host.define_method(:permittable_configured_csrf_key) { key }
      end

      def resolve_rule
        if @action
          @subject.permit_rule_for(@action) || record_problem("has no contract covering ##{@action}")
        else
          contracts = @subject.permittable_contracts
          case contracts.length
          when 0 then record_problem("declares no contracts")
          when 1 then contracts.first
          else
            raise ArgumentError, "#{LABEL}: #{subject_name} declares #{contracts.length} contracts — " \
                                 "disambiguate with accept_params(...).for_action(:action)"
          end
        end
      end

      def record_problem(problem)
        @problem = problem
        nil
      end

      def resolve_subject(subject)
        return subject if subject.respond_to?(:permit_rule_for)
        return subject.class if subject.class.respond_to?(:permit_rule_for)

        raise ArgumentError, "#{LABEL}: the subject of accept_params/reject_params must include Permittable (got #{subject.inspect})"
      end

      # A hash echoed into a failure message, which lands in CI logs, goes out
      # redacted the way a request log is: by the names `sensitive:` fields
      # registered, and by the app's config.filter_parameters when a Rails
      # application is booted. Only the printed copy is filtered; the matching
      # itself reads the real values.
      def printable(hash)
        redacted(hash).inspect
      end

      # The redacted structure itself, which differs_note walks beside the
      # real one. A rule with a root: has its hash put back under that root
      # for the app's filter, as a request logs it, so a scoped filter
      # ("payment.number", /\Apayment\.code\z/) matches; the registry pass
      # runs on the hash alone, as it does at runtime.
      def redacted(hash)
        inner = redact_sensitive(hash)
        filter = parameter_filter
        return inner unless filter
        return filter.filter(inner) unless @root

        key = @root.to_s
        filter.filter(key => inner)[key]
      end

      # The registry's names, by whatever it can answer: #include?, else its
      # #names matched the way the registry matches (case-insensitive
      # substring). One with neither is left to its #to_proc in
      # parameter_filter. A masked value is replaced whole, a Hash included.
      # An ActionController::Parameters is unwrapped, so its nested values
      # are reached too.
      def redact_sensitive(value)
        value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
        return value.map { |item| redact_sensitive(item) } if value.is_a?(Array)
        return value unless value.is_a?(Hash)

        registry = Permittable.filter_parameter_registry
        value.to_h do |key, item|
          [key, sensitive_name?(registry, key) ? Permittable::FilterParameterRegistry::FILTERED : redact_sensitive(item)]
        end
      end

      def sensitive_name?(registry, key)
        if registry.respond_to?(:include?)
          registry.include?(key)
        elsif registry.respond_to?(:names)
          name = key.to_s.downcase
          registry.names.any? { |sensitive| name.include?(sensitive.to_s.downcase) }
        else
          false
        end
      end

      # Rails' ParameterFilter over the app's config.filter_parameters, plus
      # the registry's own #to_proc when it can answer neither #include? nor
      # #names (a proc masks only Strings, but it is all such a registry
      # offers). ActiveSupport::ParameterFilter is not loaded by
      # `require "active_support"` before 7.0, and a Rails 6.1 app without
      # ActionDispatch::Request has not loaded it either; it has been
      # requirable since 6.0.
      def parameter_filter
        filters = []
        app = defined?(Rails) && Rails.respond_to?(:application) && Rails.application
        filters.concat(Array(app.config.filter_parameters)) if app
        registry = Permittable.filter_parameter_registry
        filters << registry.to_proc unless registry.respond_to?(:include?) || registry.respond_to?(:names)
        return if filters.empty?

        begin
          require "active_support/parameter_filter"
        rescue LoadError
          return
        end
        ActiveSupport::ParameterFilter.new(filters)
      end

      # The registry matches by substring, like Rails (`pin` also redacts
      # `shipping`), so an expected and an actual hash that differ only under
      # redacted names print the same. Say where they differ, by name only.
      def differs_note
        return "" unless @returning

        expected = ActiveSupport::HashWithIndifferentAccess.new(@returning).to_h
        actual = @result.to_h
        return "" if same_value?(expected, actual) || printable(expected) != printable(actual)

        # A filter on the root itself masks the whole hash, leaving the root as the one path.
        paths = differing_paths(expected, actual, redacted(expected), redacted(actual)).map { |path| path || @root.to_s }
        paths.empty? ? "" : "; differs at: #{paths.join(', ')}"
      end

      # Walks the real hashes beside their redacted copies and stops at the
      # redaction boundary: a node the copy shows as masked is named by its
      # path alone when the real values differ, and not entered, since a key
      # or an index below it is as secret as its value.
      def differing_paths(expected, actual, expected_masked, actual_masked, prefix = nil)
        filtered = Permittable::FilterParameterRegistry::FILTERED
        masked = expected_masked == filtered || actual_masked == filtered
        if !masked && expected.is_a?(Hash) && actual.is_a?(Hash)
          (expected.keys | actual.keys).flat_map do |key|
            differing_paths(expected[key], actual[key], expected_masked[key], actual_masked[key], [prefix, key].compact.join("."))
          end
        elsif !masked && expected.is_a?(Array) && actual.is_a?(Array) && expected.length == actual.length
          expected.each_index.flat_map do |i|
            differing_paths(expected[i], actual[i], expected_masked[i], actual_masked[i], "#{prefix}[#{i}]")
          end
        else
          same_value?(expected, actual) ? [] : [prefix]
        end
      end

      def summary(violations)
        violations.map { |v| v[:code] ? "#{v[:param]} (#{v[:code]})" : v[:param] }.join(", ")
      end

      # An anonymous controller class has no name, and a Contract instance
      # never does, so the fallback names the kind of subject it is.
      def subject_name
        (@subject.respond_to?(:name) && @subject.name) ||
          (@subject.is_a?(Permittable::Contract) ? "the contract" : "the controller")
      end

      def action_label
        @action ? " for ##{@action}" : ""
      end
    end
  end
end

RSpec.configure { |config| config.include Permittable::Matchers } if defined?(RSpec) && RSpec.respond_to?(:configure)
