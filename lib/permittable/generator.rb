require "ripper"

module Permittable
  # Drafts a permit_params contract from what the app already knows: the
  # model's columns (types, NOT NULL, database defaults) and, when the
  # controller source is available, the params calls already in it — both
  # spellings, `params.require(:user).permit(:name, tags: [])` and Rails 8's
  # `params.expect(user: [:name, tags: []])`. The draft is a
  # STARTING POINT, not an oracle — everything the generator cannot know for
  # sure is marked with a TODO comment instead of guessed, and the whole
  # contract is emitted in monitor mode so pasting it changes nothing until
  # the TODOs are reviewed and the mode is flipped.
  #
  #   Permittable::Generator.for_controller(UsersController, source: File.read(path))
  #   Permittable::Generator.draft(model: User)
  #
  # Rails apps get the same thing as a rake task:
  #
  #   bin/rails permittable:generate                      # every uncovered controller
  #   bin/rails "permittable:generate[UsersController]"   # one controller
  module Generator
    DEFAULT_ACTIONS = %i[create update].freeze
    SKIPPED_COLUMNS = %w[created_at updated_at].freeze

    # One column as the drafting code sees it: the database facts, plus what
    # the MODEL layers on top — an enum accessor that changes what a client
    # sends (`enum_integers` when it stores Integers), a default the model
    # fills in, or a `sensitive` role (:sti, :locking) that makes the column
    # dangerous to leave client-writable. `default` is the comment describing
    # whichever default applies, and `unread` the error that stopped the
    # model's enum and default from being read.
    # Building these once in columns_for keeps every drafting path (columns
    # alone, or a scan typed from columns) reading the same answers.
    #
    # `assigned` marks a column the database or Rails fills in (a generated
    # primary key, a timestamp): drafted from the columns alone it is left
    # out, and a permit call that lists it gets it typed from the schema, but
    # never `required`, since no client has to send it. A primary key the
    # client must send (a natural key) is not assigned (see assigned?).
    #
    # `rule` and `listed` are how column_line is told what it is drafting
    # for: the rule (see render) and whether the controller's permit call
    # lists the column. They ride on the column, set by in_rule, so the scan
    # path hands them to column_line without its own methods changing.
    DraftColumn = Struct.new(:name, :type, :null, :default, :default_function, :enum, :enum_integers, :sensitive,
                             :unread, :rule, :listed, :assigned, :array, :array_default, :precision, :scale,
                             keyword_init: true) do
      def in_rule(rule, listed: false)
        self.class.new(**to_h, rule: rule, listed: listed)
      end
    end

    # Column type => contract type. Document-shaped columns map onto the
    # opaque `:json` field — the shape stays undeclared, which is what a
    # jsonb column is for, and `max_depth:`/`length:` can bound it later.
    # Anything absent here (binary, geometry, ...) has no faithful
    # representation and becomes a TODO comment rather than a guess.
    COLUMN_TYPES = {
      string: :string, text: :string, citext: :string, uuid: :string,
      integer: :integer, bigint: :integer, float: :float, decimal: :decimal,
      boolean: :boolean, date: :date, datetime: :datetime,
      timestamp: :datetime, timestamptz: :datetime,
      json: :json, jsonb: :json, hstore: :json
    }.freeze

    # What a source scan recovered from the `params.permit` and Rails 8
    # `params.expect` calls already in a controller. `scalars` are plain
    # `:key` arguments, `arrays` are `key: []`, `nested` maps `key: [:a, :b]`
    # onto its sub-keys, `nested_arrays` maps the `key: [[:a, :b]]` an
    # `expect` call spells an array of hashes with, and `unparsed` keeps
    # verbatim anything the conservative parser would otherwise have silently
    # dropped. `conflicts` names each key permitted in more than one shape
    # (see resolve_conflicts), and `undecided` lists the keys among them
    # drafted as no shape at all. What parsed fine but belongs outside the
    # chosen root's contract is kept apart from `unparsed`, so its TODO can
    # say why: `route_params` holds what is never a body field (a single-key
    # expect lookup, and what an expect call spells beside its envelope);
    # `rootless` holds the keys of the rootless calls once an envelope won —
    # a filter or a body, the scan cannot tell; `other_envelopes` maps each
    # losing root onto its calls, spelled as the source spells them. `calls`
    # counts the params calls found, and `default_roots` lists the chosen
    # root when a `params.fetch(root, default)` answered requests without it.
    # `unread` quotes each permit call whose arguments could not be read.
    Scan = Struct.new(:root, :scalars, :arrays, :nested, :nested_arrays, :unparsed, :conflicts, :undecided,
                      :route_params, :rootless, :other_envelopes, :calls, :default_roots, :unread, keyword_init: true) do
      def found?
        calls.positive? || !Array(unread).empty?
      end

      # Whether the chosen root's calls parsed into any field. A draft checks
      # its lines instead (Generator.declares_field?): a scanned key whose
      # column has no contract type is a field here but only a TODO there.
      def fields?
        [scalars, arrays, nested, nested_arrays].any? { |shape| !shape.empty? }
      end
    end

    # `params` itself, not the tail of another name: `user_params.permit(...)`
    # is called on a helper's result (`params.require(:user)`, say), whose
    # root a rootless read of it would drop. `@params` and `$params` are
    # variables, except `@_params`, the one Rails itself keeps the controller's
    # params in. A `.` before it is fine: `self.params.permit(...)` is the
    # real thing.
    PARAMS = /(?<![\w@$])(?:@_)?params/

    # One permit call, with an optional leading root lookup — `.require(:root)`,
    # `[:root]` or the old scaffold's `.fetch(:root, default)`, read as the
    # same root — the root spelled `:user`, `"user"` or `'user'` (ROOT; groups
    # 1-3, 4-6 and 7-9 for the three lookups. A String root's content is
    # masked, so it is read back by offset like any argument). Each lookup
    # closes its own way: only `fetch` takes a default, an argument or a
    # block. Any of the dots may be `&.`, `params&.require(:user)&.permit(...)`
    # included. The args capture (group 10) tolerates brackets and newlines
    # but not parentheses. Without parentheses (`permit :name,
    # :email`, common in older controllers) it is empty and the arguments run
    # to the end of the statement: see call_args. `permit!` (group 11) has no
    # arguments to read, and an opening parenthesis (group 12) means a method
    # call in the arguments: see permit_call.
    ROOT = /\s*(?::(\w+)|"([^"\n]*)"|'([^'\n]*)')\s*/
    PERMIT_CALL = /#{PARAMS}\s*(?:&?\.\s*require\(#{ROOT}\)|\[#{ROOT}\]|&?\.\s*fetch\(#{ROOT}(?:,[^()]*)?\)
                   (?:\s*\{(?:[^{}]|\{[^{}]*\})*\})?)?\s*&?\.\s*
                   permit(?:\(([^()]*)\)|[ \t]+(?=[^\s(])|(!)|(\())/mx

    # A permit call reached through anything PERMIT_CALL does not read — a
    # nested `[:user][:profile]`, `dig`, `except(...)`, a `fetch` default that
    # is a method call: some chain of `[...]`, `.method(...)` and `{...}`
    # links (group 1) between `params` and a permit. scan keeps the ones
    # PERMIT_CALL did not already match as unread calls. The chain is
    # bracketed and parenthesised one level deep, and at most eight links long,
    # which is as far as it is guessed: an unbounded chain made a file of
    # nothing but `params.` quadratic.
    UNREAD_CHAIN = /#{PARAMS}((?:(?>[ \t]*(?:\[[^\[\]]*\]|\{(?:[^{}]|\{[^{}]*\})*\})|
                     \s*&?\.\s*\w+[!?]?(?:\((?:[^()]|\([^()]*\))*\))?)){1,8})
                     \s*&?\.\s*permit(?:[(!]|[ \t]+(?=[^\s(]))/mx

    # A trailing `if`/`unless`/`rescue` modifier on a paren-less call, which
    # is not one of its arguments.
    # At the start too: `permit if admin?` has no arguments at all.
    BARE_MODIFIER = /(?:\A|\s+)(?:if|unless|rescue)\s.*\z/m

    # One Rails 8 `params.expect` call — the replacement for
    # `require(...).permit(...)`, and the reason this scanner exists twice: a
    # Rails 8 controller has no permit calls to read, so without this the
    # generator would fall back to columns alone and lose everything the app
    # already knows about its own params. Same conservative capture as
    # PERMIT_CALL: brackets and newlines are fine, a parenthesis means a
    # method call in the arguments and the whole call is skipped rather than
    # half-read — it is kept as an unread call instead, group 2 being its
    # opening parenthesis (see PERMIT_CALL).
    EXPECT_CALL = /#{PARAMS}\s*&?\.\s*expect(?:\(([^()]*)\)|[ \t]+(?=[^\s(])|(\())/m

    # The required root envelope of an expect call: `user: [...]`, where the
    # brackets hold fields. Which brackets hold fields is `envelope`'s call,
    # not this pattern's: not the empty `tag_names: []` of an array-of-scalars
    # root, and not the `comments: [[...]]` of an array-of-hashes root,
    # neither of which a rooted contract can express. Rails reads `[[...]]` as
    # an array of hashes only when the outer list holds that one element;
    # `[[:name, :email], :age]` is the flat list `[:name, :email, :age]`.
    EXPECT_ENVELOPE = /\A(\w+):\s*\[(.*)\]\z/m

    # An envelope whose fields cannot be read: they live in a constant
    # (`post: PERMITTED_PARAMS`) or a local (`post: permitted_keys`), or a
    # word list holds a key that is not a plain one (`post: %i[first-name]`).
    # Rails requires `post` whatever its value holds, so the root can still
    # be read; read as a rootless argument it let a `params.permit(:page)`
    # beside it take the root, and dropped the root when it stood alone. A
    # value that opens with `[` is an array: EXPECT_ENVELOPE's fields, or a
    # root a rooted contract cannot express (see there), never this.
    EXPECT_OPAQUE_ENVELOPE = /\A(\w+):\s*([^\[\s].*)\z/m

    # A %i/%w word list, or %I/%W: RuboCop's default Style/SymbolArray and
    # Style/WordArray rewrite `[:name, :email]` into `%i[name email]`, and
    # Rails reads the two alike. Delimited by `[]`, `{}`, `<>`, or the same
    # punctuation at both ends — not `()`, as a parenthesis already makes the
    # whole call unreadable (see PERMIT_CALL). The words are the text between
    # the delimiters, whichever alternative matched.
    WORD_LIST = /%[iIwW](?:\[[^\[\]]*\]|\{[^{}]*\}|<[^<>]*>|([^\w\s(),\[\]{}<>])(?:(?!\1).)*\1)/m

    # A list among the filters, splatted or not: `[:name, :email]`, or a word
    # list once bracket_word_lists has spelled it so. Rails flattens the
    # filters it is given, so its elements are filters in their own right.
    # Only a flat one: a list holding a list is left whole, unparsed.
    LIST_ARG = /\A(?:\*\s*)?\[([^\[\]]*)\]\z/

    # The key of a single-key rootless EXPECT lookup that is a route param,
    # not input: the Rails 8 scaffold's `Post.find(params.expect(:id))`, or a
    # nested resource's `params.expect(:post_id)`. Only an expect call with
    # that one key counts: `params.expect(:id, :q)` is a filter that names an
    # id, and `params.permit(:group_id)` is mass assignment, not a lookup.
    ROUTE_PARAM_KEY = /\A(?:id|\w+_id)\z/

    # A permit key: `:name`, `"name"`, or `'name'` (quotes must match —
    # anything else stays unparsed rather than guessed).
    SCALAR_KEY = /\A(?::(\w+)|"(\w+)"|'(\w+)')\z/
    ARRAY_ARG  = /\A(\w+):\s*\[\s*\]\z/m
    NESTED_ARG = /\A(\w+):\s*\[([^\[\]]*)\]\z/m
    # expect-only: `comments: [[:body, :author]]` is an array of hashes.
    NESTED_ARRAY_ARG = /\A(\w+):\s*\[\s*\[([^\[\]]*)\]\s*\]\z/m

    # The shapes a scanned key can take, richest first, with how a conflict
    # TODO names each (see resolve_conflicts).
    SHAPES = {
      nested_arrays: "an array of hashes", nested: "a nested hash", arrays: "an array", scalars: "a scalar"
    }.freeze
    HASH_SHAPES = %i[nested nested_arrays].freeze

    # One params call, or one envelope of an expect call, at its offset in
    # the source. `route_params` are never body fields, whichever root wins:
    # the arguments an expect call spells beside its envelope, and the key of
    # a single-key route-param lookup (ROUTE_PARAM_KEY). `spelling` is how an
    # envelope's TODO quotes it if it loses. `unread` is the first line of a
    # call whose arguments could not be read: it has no fields, only a root to
    # count toward the choice of envelope (choose_root) and a TODO to quote.
    Call = Struct.new(:position, :root, :fields, :route_params, :spelling, :default_root, :unread)
    private_constant :Call

    # Comment tokens. Ripper (stdlib) is used rather than a regexp because `#`
    # is only a comment sometimes — it also appears inside string literals and
    # `#{}` interpolation, and a permit call inside interpolation IS live code.
    # String CONTENT is deliberately kept: `permit("name")` is a supported
    # spelling, and its keys live in string tokens.
    COMMENT_TOKENS = %i[on_comment on_embdoc on_embdoc_beg on_embdoc_end].freeze

    # A string/heredoc/regexp literal's CONTENT, as opposed to the Ruby
    # syntax around it. Used by masked_source — see there for why this is
    # kept apart from comments rather than treated the same way.
    STRING_CONTENT_TOKENS = %i[on_tstring_content].freeze

    # What a masked string/heredoc/regexp content token's characters become,
    # except `(`/`)` (see mask_content): not a word character, so `params`,
    # `permit`, `require`, and `expect` can never spell out of it.
    MASK_CHAR = "\u0000".freeze

    # What a scalar column with no contract type (`time`, `binary`, an
    # adapter's own `inet`) is told: a client sends it as text, such as "07:30",
    # so a nested block or an array would refuse what the legacy permit took.
    AS_TEXT_ADVICE = "declare it by hand; a client sends it as text, so `:string` with a `format:` fits".freeze
    TEXT_ARRAY_ADVICE = "declare it by hand; its elements are sent as text, so `array ..., of: :string` fits".freeze
    DOCUMENT_ARRAY_ADVICE = "declare it as an `array ... do` block of documents".freeze

    # How much of a permit call it could not read its TODO quotes.
    UNREAD_SPELLING_LIMIT = 80

    module_function

    # `source` with its comments removed. A controller keeping a commented-out
    # `params.require(:admin).permit(:superuser)` for reference had :admin
    # drafted as its root and :superuser as a permitted field — a wrong
    # suggestion, and a security-flavoured one, from a line that does not run.
    #
    # Anything Ripper cannot lex falls back to the source unchanged, so a
    # syntactically odd file scans exactly as it did before rather than not at
    # all.
    def executable_source(source)
      tokens = code_tokens(source)
      return source unless tokens

      tokens.map { |token| token[2] }.join
    rescue StandardError
      source
    end

    # executable_source with every string/heredoc/regexp literal's CONTENT
    # run through mask_content, same length so a MatchData's offsets against
    # this text still locate the same characters in executable_source.
    #
    # A call spelled out as TEXT inside a string — a log line quoting
    # `params.require(:admin).permit(:superuser)` for humans — has no
    # `params`, `permit`, `require`, or `expect` left once masked, so
    # PERMIT_CALL and EXPECT_CALL can no longer match it there; the same
    # conflation as a `#` comment (see executable_source), just reached
    # through a string literal instead. A REAL call's own string argument
    # (`permit("name")`) still matches: `params`, `.`, `permit`, and the
    # parens around it are code tokens, never string content, so masking
    # never touches them — only the argument text inside the parens is
    # masked here, and scan reads that text back out of executable_source by
    # offset rather than off this string.
    def masked_source(source)
      tokens = code_tokens(source)
      return source unless tokens

      tokens.map { |token| STRING_CONTENT_TOKENS.include?(token[1]) ? mask_content(token[2]) : token[2] }.join
    rescue StandardError
      source
    end

    # One string/heredoc/regexp content token, masked: every character
    # becomes MASK_CHAR except `(`/`)`, which are left alone. Keeping parens
    # literal costs nothing PERMIT_CALL/EXPECT_CALL look for — the words
    # they require are gone either way — and keeps a call already open
    # before the string closing on the same paren it always did: a lenient
    # lex can swallow real code into an unterminated string's content, exactly
    # as a stray `"` does today (see the "mismatched quotes" scan spec), and
    # masking every character there would eat the `)` that call is
    # conservatively parsed with.
    def mask_content(text)
      text.gsub(/[^()]/, MASK_CHAR)
    end

    # The lexed tokens shared by executable_source and masked_source, with
    # comments already dropped — nil when Ripper could not lex `source` at
    # all, or found nothing.
    # A comment token carries its line's newline ("# note\n"), so dropping
    # it whole joined that line to the next. A parenthesised call never
    # noticed; a paren-less one ends at its line (see bare_args_end), so the
    # newline is kept.
    def code_tokens(source)
      tokens = Ripper.lex(source)
      return nil if tokens.nil? || tokens.empty?

      tokens.filter_map do |token|
        next token unless COMMENT_TOKENS.include?(token[1])

        [token[0], :on_nl, "\n", token[3]] if token[2].end_with?("\n")
      end
    end

    # Merge every `params.permit` and `params.expect` call found in the
    # EXECUTABLE part of `source` into one Scan, under one root (see
    # choose_root), matching how a controller normally sticks to one
    # envelope across actions. Comments are stripped first for both call shapes — a
    # commented-out `expect` is no more code than a commented-out `permit`.
    #
    # The root is chosen from ALL the calls before any field is merged,
    # because one rooted contract can express only one envelope. A Rails 8
    # scaffold's `Post.find(params.expect(:id))` in `set_post`, or an index
    # action's `params.permit(:page)`, sits beside `params.expect(post: [...])`
    # and is a route param or a filter, not a body field — merged in, it was
    # drafted as `optional :id` inside the `post` envelope. So only the chosen
    # root's calls become fields; another envelope, and a rootless call once
    # there is an envelope, stay visible as TODOs. A file of only rootless
    # calls is a filter contract and still drafts them as fields.
    #
    # The calls are read in SOURCE order, whichever spelling each uses:
    # scanning every permit call before every expect call made "first seen"
    # mean "first permit call", so a later search form could outrank the
    # expect envelope above it. The sort is made stable by the index, because
    # the envelopes of one expect call share a position and `sort_by` alone
    # may reorder them.
    #
    # `model:` names the envelope a Rails form for that model sends; see
    # choose_root. `exclude:` lists roots (nil for the rootless calls) that
    # may not be chosen — see for_controller.
    def scan(source, model: nil, exclude: [])
      result = Scan.new(root: nil, scalars: [], arrays: [], nested: {}, nested_arrays: {}, unparsed: [],
                        conflicts: [], undecided: [], route_params: [], rootless: [], other_envelopes: {}, calls: 0,
                        default_roots: [], unread: [])
      raw = source.to_s
      source = executable_source(raw)
      masked = masked_source(raw)
      found = matches(masked, PERMIT_CALL)
      permits = found.filter_map { |match| permit_call(source, masked, match) }
      read = found.to_h { |match| [match.begin(0), true] }
      permits += matches(masked, UNREAD_CHAIN).reject { |match| read[match.begin(0)] }.map do |match|
        unread_call(source, match, group(source, match, 1)[/\A\s*&?\.\s*dig\(\s*:(\w+)\s*\)\z/, 1])
      end
      expects = matches(masked, EXPECT_CALL).filter_map do |match|
        args, finish = match.begin(2) ? [nil, :unreadable] : call_args(source, masked, match, 1)
        next unread_call(source, match, source[match.end(0)..][/\A\s*(\w+):/, 1]) if finish == :unreadable

        expect_calls(match.begin(0), split_args(args)) if args
      end
      calls = (permits + expects).flatten.sort_by.with_index { |call, index| [call.position, index] }
      unread = calls.select(&:unread)
      result.unread = unread.map(&:unread).uniq
      result.calls = permits.size + expects.size - unread.size
      result.root = choose_root(calls, model&.name && default_root(model), exclude)
      calls.each { |call| merge_call(result, call) }
      resolve_conflicts(result)
      drop_drafted_todos(result)
      result
    end

    def matches(source, pattern)
      source.to_enum(:scan, pattern).map { Regexp.last_match }
    end

    # The real text under one of masked_source's MatchData groups, read back
    # out of `source` (executable_source, not masked_source) at the same
    # offsets — nil when the group did not participate in the match. See
    # masked_source for why a matched call's own text lives in `source`
    # rather than in the MatchData itself.
    def group(source, match, index)
      return nil unless match.begin(index)

      source[match.begin(index)...match.end(index)]
    end

    # Draft a contract for one controller: model inferred from
    # controller_name (or passed explicitly), permit calls scanned from
    # `source:` when given. Returns nil when there is nothing to draft from.
    #
    # When the chosen root cannot be drafted at all — the model's envelope
    # permits only a binary column, and the model has no column a contract
    # can declare — the next candidate root is tried rather than returning
    # nil, until one drafts or none is left: a draft rooted at the other
    # envelope in the file is a better starting point than no draft, and it
    # is what master drafted.
    #
    # `except:` names actions of DEFAULT_ACTIONS to leave out of the draft —
    # the ones Permittable.audit_ignore names (see targets). With none left
    # there is nothing to draft.
    def for_controller(controller, source: nil, model: nil, except: [])
      return nil if (DEFAULT_ACTIONS - except.map(&:to_sym)).empty?

      model ||= infer_model(controller)
      excluded = []
      loop do
        scan = scan(source, model: model, exclude: excluded)
        result = draft(model: model, scan: scan, except: except)
        return result if result || !scan.found? || excluded.include?(scan.root)

        excluded << scan.root
      end
    end

    # What `permittable:generate` drafts when no controller is named, as
    # { controller => actions to leave out of its draft }: every controller
    # with no contract yet, less what the audit ignores (Audit.ignore_reason).
    # ActiveStorage's direct uploads controller is the case this exists for —
    # it was drafted, and a contract pasted into a gem's controller is not
    # one the app can keep. A "controller#action" entry takes only that
    # action out of the draft, and so does an action the controller does not
    # define (see undefined_actions): a SessionsController with only `create`
    # and `destroy` gets no `:update` rule, and ApplicationController, which
    # defines neither, would otherwise hand its rule to every controller
    # below it. A controller with no drafted action left is skipped. Naming a
    # controller to the task drafts it regardless (see named_target), the way
    # it drafts a covered one.
    def targets(controllers, ignore: Permittable.audit_ignore, root: Audit.app_root)
      taken = Audit.taken_keys(controllers, [])
      controllers.each_with_object({}) do |controller, found|
        next if controller.respond_to?(:permittable_contracts) && controller.permittable_contracts.any?

        undefined = undefined_actions(controller)
        skipped = DEFAULT_ACTIONS.select do |action|
          Audit.ignore_reason(controller, action, ignore: ignore, root: root, taken: taken) || undefined.include?(action)
        end
        found[controller] = skipped unless skipped == DEFAULT_ACTIONS
      end
    end

    # What to leave out of the draft of a controller named to the task: the
    # drafted actions it does not define, as in the sweep — unless it defines
    # none of them. Then the name is all there is to go on, and it is drafted
    # whole, as it always was.
    def named_target(controller)
      undefined = undefined_actions(controller)
      undefined == DEFAULT_ACTIONS ? [] : undefined
    end

    # The drafted actions `controller` does not define, by the audit's own
    # reading of it (Audit.missing_lookup): not just its action_methods, since
    # an `action_missing` handler or a template answers an action with no
    # method, and a controller that cannot list its actions is assumed to
    # define them all. A second definition here would drift from what
    # permittable:audit then calls stale.
    #
    # Reading it can build the controller (see Audit.dispatchable?), which
    # rescues only a StandardError. A controller whose `initialize` raises a
    # ScriptError, such as NotImplementedError, would abort the whole sweep,
    # which never built a controller before. It is inconclusive, so it is
    # assumed to define both, the same answer as one that cannot list them.
    def undefined_actions(controller)
      missing = Audit.missing_lookup(controller)
      DEFAULT_ACTIONS.select { |action| missing[action.to_s] }
    rescue StandardError, ScriptError
      []
    end

    # The core: knowledge in (columns and/or a scan), snippet out. Returns a
    # String of valid Ruby, or nil when neither source of knowledge exists —
    # or when neither can declare a single field, since a contract of only
    # TODO lines raises `a contract must declare at least one field` the
    # moment it is pasted.
    def draft(model: nil, scan: nil, except: [])
      columns = columns_for(model)
      scan = nil unless scan&.found?
      return nil unless columns || scan
      return column_draft(model, unassigned(columns), [], except: except) unless scan

      shared = scanned_lines(scan, listed_columns(columns, :shared), model: model)
      return fallback_draft(model, scan, columns, except: except) unless declares_field?(shared)

      render(root: scan.root, model: columns && model, except: except) do |rule|
        scanned_lines(scan, listed_columns(columns, rule), model: model)
      end
    end

    # The columns worth drafting without a permit call to name them: not the
    # ones the database or Rails assigns (see DraftColumn).
    def unassigned(columns)
      columns.values.reject(&:assigned)
    end

    # The columns as one rule drafts them (see DraftColumn#in_rule), each
    # marked listed: on the scan path a column is drafted only because the
    # controller's own calls name it.
    def listed_columns(columns, rule)
      columns&.transform_values { |column| column.in_rule(rule, listed: true) }
    end

    # Whether any line declares a field. Scan#fields? cannot answer this
    # alone: a scanned key whose column has no contract type (binary,
    # geometry) drafts only a TODO.
    def declares_field?(lines)
      lines.any? { |line| !line.start_with?("#") }
    end

    # A scan that found calls but no fields — `permit(*PERMITTED)`, or every
    # call belonging to another envelope — drafted a contract with only TODO
    # lines, which raises `a contract must declare at least one field` the
    # moment it is pasted. The columns are the next best knowledge, so they
    # are drafted instead, with the scan's TODOs kept beneath them — minus
    # any column the scan's TODOs say is not drafted: a key permitted in
    # shapes that accept different input, and a route param.
    #
    # The scan's rootlessness is kept only when the rootless calls carried a
    # body field (see rootless_body?): a rootless `params.permit(*KEYS)`
    # controller drafted under the model's root would answer 400 to every
    # request it already serves once enforced. A "rootless" scan that found
    # only a route-param lookup — `Post.find(params.expect(:id))` beside a
    # `permit(policy(@post).permitted_attributes)` the scanner skips — says
    # nothing about the body, so it gets the model's root, as master drafted.
    # With no columns either there is nothing loadable to draft, so nil.
    def fallback_draft(model, scan, columns, except: [])
      return nil unless columns

      root = scan.root || (rootless_body?(scan) ? nil : default_root(model))
      undrafted = (Array(scan.undecided) + Array(scan.route_params).filter_map { |arg| scalar_key(arg) }).map(&:to_s)
      drafted = columns.reject { |_, column| column.assigned }.except(*undrafted)
      # As in drop_drafted_todos: a rootless key the columns now declare is
      # not also a "not in this contract" TODO.
      scan = scan.dup.tap { |copy| copy.rootless = Array(scan.rootless).reject { |arg| drafted.key?(scalar_key(arg).to_s) } }
      column_draft(model, drafted.values, scan_todo_lines(scan), root: root, except: except)
    end

    # Whether a rootless scan's calls carried at least one body field —
    # parsed, unparsable, or permitted in conflicting shapes. Route-param
    # lookups are filed under `route_params`, not here.
    def rootless_body?(scan)
      scan.fields? || !scan.unparsed.empty? || !Array(scan.conflicts).empty?
    end

    # A draft from the columns, or nil when none of them has a contract type
    # to declare it with (render returns nil for a body of comments only).
    def column_draft(model, columns, todos, root: default_root(model), except: [])
      render(root: root, model: model, except: except) do |rule|
        column_lines(columns.map { |column| column.in_rule(rule) }) + todos
      end
    end

    def infer_model(controller)
      return nil unless controller.respond_to?(:controller_name)

      model = controller.controller_name.classify.safe_constantize
      model.respond_to?(:columns) ? model : nil
    end

    # Every column, keyed by name — or nil when there is no model or its
    # schema is unreachable (same philosophy as the drift guard: never let
    # generation crash on a half-migrated database). All of them, the
    # primary key and timestamps too: this is also where a permitted key's
    # type is looked up, and a column left out here read as "not a
    # database column". What is drafted without a permit call is narrowed
    # later (see DraftColumn#assigned).
    def columns_for(model)
      columns = schema_columns(model)
      columns&.to_h { |column| [column.name, draft_column(model, column)] }
    end

    # Only schema access is rescued here. The model introspection layered on
    # top (draft_column) must not share this rescue: an error there would
    # otherwise discard EVERY column — the draft silently falls back to a
    # scan alone, or to nothing — for what is one column's problem.
    #
    # The rescue is scoped to ActiveRecord::ActiveRecordError, same as
    # ColumnGuard.schema_reachable? and for the same reason: a genuinely
    # unreachable schema (no database yet, table not migrated) degrades to
    # no columns, but a real bug — a broken custom type adapter, a NameError
    # from a typo — must keep surfacing instead of quietly emitting an empty
    # draft. The defined? guard keeps this gem loadable without
    # activerecord, same as schema_reachable? (a host without it duck-types
    # `model:` and cannot raise an ActiveRecordError in the first place).
    def schema_columns(model)
      return nil unless model.respond_to?(:columns)
      return nil unless model.table_exists?

      model.columns
    rescue StandardError => e
      raise unless defined?(ActiveRecord::ActiveRecordError) && e.is_a?(ActiveRecord::ActiveRecordError)

      nil
    end

    # The sensitive role is read OUTSIDE model_facts' rescue: it only
    # compares the column's name with the model's STI and locking settings,
    # and a failed enum or default read must not also make `type` or
    # `lock_version` client-writable.
    def draft_column(model, column)
      DraftColumn.new(name: column.name, type: draft_type(model, column), null: column.null,
                      default_function: column.respond_to?(:default_function) && column.default_function,
                      array: column.respond_to?(:array?) && column.array? == true,
                      array_default: array_default?(column.default),
                      precision: column.respond_to?(:precision) && column.precision,
                      scale: column.respond_to?(:scale) && column.scale,
                      sensitive: sensitive_role(model, column.name), assigned: assigned?(model, column),
                      **model_facts(model, column))
    end

    # The type a client's value is cast through: the model's attribute type
    # (`attribute :prefs, :json` over a text column, `attribute :flag,
    # :boolean` over an integer one), which is what assignment accepts, not
    # the column's. :serialized stands for serialize/store, whose Ruby value
    # (a Hash, an Array) the column's text type does not describe. An
    # attribute type that is nil or has no contract type (a custom type)
    # leaves the column's.
    def draft_type(model, column)
      return column.type unless model.respond_to?(:type_for_attribute)

      attribute = model.type_for_attribute(column.name)
      return :serialized if defined?(ActiveRecord::Type::Serialized) && attribute.is_a?(ActiveRecord::Type::Serialized)

      COLUMN_TYPES.key?(attribute.type) ? attribute.type : column.type
    end

    # Whether the database or Rails fills the column in, so no client has to
    # send it. A timestamp is; a primary key only when the database really
    # generates it: an auto-increment column (the adapter says so, wherever
    # it sits in the key: MySQL allows `PRIMARY KEY (region, id)` with `id
    # AUTO_INCREMENT`), or a key with a default or a default function (a
    # uuid). An adapter without that flag falls back to the integer of a
    # single-column key. A natural key (`sku`, a `create_table ..., id:
    # :string`) or a part of a composite key with no such flag is the
    # client's to send, and is drafted like any other column.
    # Array() flattens a composite primary key (an Array in Rails 7.1+) into
    # its column names; a nil primary key becomes [].
    def assigned?(model, column)
      return true if SKIPPED_COLUMNS.include?(column.name)

      keys = Array(model.primary_key).map(&:to_s)
      return false unless keys.include?(column.name)

      auto_increment?(column, sole_key: keys.one?) || !column.default.nil? || default_function?(column)
    end

    def auto_increment?(column, sole_key:)
      return column.auto_increment? if column.respond_to?(:auto_increment?)

      sole_key && column.type == :integer
    end

    def default_function?(column)
      column.respond_to?(:default_function) && !column.default_function.nil?
    end

    # What the model adds to one column. An error reading it degrades THAT
    # column to its database facts, with the error in a TODO — rather than
    # raising, which would abort permittable:generate for every controller
    # over one odd model, or dropping the column, which would hide it. The
    # message is squished because it lands in a one-line comment, where a
    # newline would end the comment and leave the draft unparseable.
    def model_facts(model, column)
      enum = enum_for(model, column.name)
      { enum: enum && enum[:accessor], enum_integers: enum && enum[:mapping].values.all?(Integer),
        default: default_note(model, column, enum) }
    rescue StandardError => e
      { default: database_default_note(column, nil), unread: "#{e.class}: #{e.message}".squish }
    end

    # The default Rails actually applies, as a comment. One the MODEL
    # declares — `attribute :carrier, default: "post"`, `enum ..., default:
    # :pending` — never reaches the schema, yet it fills the field on create
    # just as a database default does, so it too keeps a NOT NULL column
    # from being `required`. It wins over the database's, as it does in
    # Rails.
    def default_note(model, column, enum)
      declared = model_default(model, column.name, enum)
      declared ? "model default: #{declared}" : database_default_note(column, enum)
    end

    # An enum's database default is its stored integer; shown as its key
    # (`"pending"`, not `0`), which is what the drafted field accepts.
    def database_default_note(column, enum)
      default = column.default
      return nil if default.nil?

      default = enum[:mapping].find { |_key, value| value.to_s == default.to_s }&.first || default if enum
      "database default: #{default.inspect}"
    end

    # `_default_attributes` (nodoc, but what `column_defaults` is built from
    # in every supported Rails, 6.1–8.1) holds a UserProvidedDefault for each
    # default the model declares; the rest came from the database. Read per
    # attribute rather than through column_defaults, which evaluates every
    # Proc default at once.
    #
    # The note is written from the default AS DECLARED (its private
    # `user_provided_value`, the same in 6.1–8.1), never from `value`:
    # casting runs the attribute type's code, which is the app's, and can
    # raise — `attribute :prefs, :json, default: {}` does. A Proc is not
    # called either: drafting must not run app code with side effects, and
    # today's value says nothing about tomorrow's. An enum default declared
    # by its stored value is shown as its key, like a database one.
    def model_default(model, name, enum)
      return nil unless model.respond_to?(:_default_attributes) && defined?(ActiveModel::Attribute::UserProvidedDefault)

      attribute = model._default_attributes[name]
      return nil unless attribute.is_a?(ActiveModel::Attribute::UserProvidedDefault)

      declared = attribute.send(:user_provided_value)
      return "computed by a Proc" if declared.is_a?(Proc)
      return nil if declared.nil?

      declared = enum[:mapping].key(declared) || declared if enum
      default_literal(declared)
    end

    # How a declared default reads in a comment: strings and Symbols (an
    # enum key given as `:pending`) quoted, numbers and times as people
    # write them — `1.5` rather than BigDecimal's `0.15e1`. Anything else is
    # inspected and squished, since the note must stay on one line.
    def default_literal(value)
      case value
      when String, Symbol then value.to_s.inspect
      when BigDecimal then value.to_s("F")
      when Numeric then value.to_s
      else value.respond_to?(:strftime) ? value.to_s : value.inspect.squish
      end
    end

    # A Rails enum stores an integer but is ASSIGNED its key: a form sends
    # "shipped", never 1, so drafting the column type (:integer) would reject
    # every legitimate request. The draft references the model's own
    # accessor rather than inlining today's keys, so adding a value to the
    # enum cannot leave the contract rejecting it.
    #
    # Rails defines the accessor for any enum name, but only an identifier
    # can be CALLED as `Model.name`: a `first-status` enum's
    # `Order.first-statuses.keys` parses as `Order.first - statuses.keys`,
    # which runs a query when the draft loads. defined_enums reaches the
    # same mapping by name. The model is also checked for the accessor
    # itself (mirrors ColumnGuard.enum_keys_expr): a name can pluralize to a
    # valid identifier that the model does not actually answer to — renamed
    # or otherwise excluded — and calling it would raise NoMethodError when
    # the draft loads.
    def enum_for(model, name)
      return nil unless model.respond_to?(:defined_enums)

      mapping = model.defined_enums[name]
      return nil unless mapping

      plural = name.pluralize
      accessor = if METHOD_NAME.match?(plural) && model.respond_to?(plural)
                   "#{model.name}.#{plural}"
                 else
                   "#{model.name}.defined_enums[#{name.inspect}]"
                 end
      { mapping: mapping, accessor: accessor }
    end

    METHOD_NAME = /\A[a-z_][a-zA-Z0-9_]*\z/

    # The role that makes a column dangerous for a client to write — :sti,
    # :locking, or nil. What the draft then does with it is column_line's
    # call, since that depends on whether the permit call lists it.
    def sensitive_role(model, name)
      # Only a model that actually uses STI: the inheritance column is set
      # (not nil) AND exists. Mass-assigning it changes which class the
      # record is loaded as — `type: "Admin"` on a signup form.
      return :sti if model.respond_to?(:inheritance_column) && model.inheritance_column.to_s == name

      :locking if locking_column?(model, name)
    end

    # Mirrors the STI check's respect for `inheritance_column = nil`: with
    # `self.lock_optimistically = false` Rails never reads or bumps the
    # column, so it is an ordinary integer and drafts as one.
    def locking_column?(model, name)
      return false unless model.respond_to?(:locking_column) && model.locking_column.to_s == name

      !model.respond_to?(:lock_optimistically) || model.lock_optimistically
    end

    # -- scan parsing -------------------------------------------------------

    # Split a permit argument list on top-level commas only, so `address:
    # [:city, :zip]` stays one argument. A list argument is replaced by its
    # elements (see LIST_ARG).
    def split_args(args)
      split_top_level(args).flat_map do |part|
        list = LIST_ARG.match(bracket_word_lists(part))
        list ? split_args(list[1]) : [part]
      end
    end

    # The top-level, comma-separated parts of `args`, as written. A word list
    # delimited by commas (`%w,name email,`) is kept whole, so it stays one
    # unreadable argument rather than the TODOs of its pieces (see WORD_LIST).
    def split_top_level(args)
      parts = [+""]
      depth = 0
      args.scan(/%[iIwW],[^,]*,|./m) do |token|
        depth += 1 if token.size == 1 && "[{".include?(token)
        depth -= 1 if token.size == 1 && "]}".include?(token)
        next parts << +"" if token == "," && depth.zero?

        parts.last << token
      end
      parts.map(&:strip).reject(&:empty?)
    end

    # `text` with each word list of plain keys spelled as the list it equals:
    # `%i[name email]` as `[:name, :email]`, `%w[]` as `[]`, so the shapes
    # above read it. A word list holding any other word — quoted, escaped or
    # interpolated — is left as written, and stays unparsed. Only for
    # matching: a TODO quotes the argument as the source spells it.
    def bracket_word_lists(text)
      text.gsub(WORD_LIST) do |list|
        words = list[3...-1].split
        words.all? { |word| word.match?(/\A\w+\z/) } ? "[#{words.map { |word| ":#{word}" }.join(', ')}]" : list
      end
    end

    # An expect call's arguments, as one Call per envelope. The bracketed
    # arguments are required root envelopes and their contents are fields.
    # Plain symbols are fields only when there is no envelope
    # (`params.expect(:q, :page)` is a rootless filter); alongside one they
    # are route params rather than body fields, so they stay visible instead
    # of being drafted as contract fields. Each envelope is its own candidate
    # root: `expect(post: [...], comment: [...])` can be where the comment
    # contract's fields live, and reading only the first envelope hid them.
    def expect_calls(position, args)
      envelopes, others = args.partition { |arg| envelope(arg) }
      return [expect_rootless_call(position, others)] if envelopes.empty?

      envelopes.each_with_index.map do |arg, index|
        root, fields = envelope(arg)
        Call.new(position, root, fields, index.zero? ? others : [], unparsed_arg(arg))
      end
    end

    # An expect argument as `[root, fields]` when it is an envelope, else nil.
    # An opaque envelope's one "field" is its value, kept as unparsable.
    #
    # The shape is judged with word lists bracketed: `user: %i[name email]`
    # is the envelope `user: [:name, :email]`, and `items: [%i[sku]]` the
    # array-of-hashes root `items: [[:sku]]`. It is judged on the elements
    # the outer list holds, as Rails does, not on the flattened fields: the
    # list is an array of hashes (or empty) only when it holds nothing but one
    # list, so `user: [%i[name email], :age]` is still the `user` envelope
    # with three fields. A bracketed envelope's fields are split as the source
    # spells them, so a TODO for one quotes it as written.
    def envelope(arg)
      listed = bracket_word_lists(arg)
      if (match = EXPECT_ENVELOPE.match(listed))
        elements = split_top_level(match[2])
        return if elements.empty? || (elements.one? && elements.first.start_with?("["))

        written = EXPECT_ENVELOPE.match(arg) || match
        [match[1].to_sym, split_args(written[2])]
      elsif (match = EXPECT_OPAQUE_ENVELOPE.match(listed))
        [match[1].to_sym, [arg.sub(/\A\w+:\s*/, "")]]
      end
    end

    # A rooted permit call is quoted as the call itself, on one line, so its
    # TODO can be found in the source it came from. `source` is
    # executable_source: `match` was found by scanning masked_source, whose
    # own text may hold placeholders rather than a real string argument's
    # characters (see masked_source), so every group is read back out of
    # `source` by position instead of off `match` directly.
    # nil when there is nothing to read (a String root that is not a plain key,
    # or `permit` with no arguments). A call whose arguments cannot be read — a
    # method call among them, or a lookup wrapped in another call — is an
    # unread Call instead (see unread_call), which scan keeps as a TODO: no
    # field is read out of it, since where it ends is a guess, but its root
    # counts toward choose_root (as one field would). `permit!` names no keys,
    # and is the one argument kept as unparsed.
    def permit_call(source, masked, match)
      root = (1..9).filter_map { |index| group(source, match, index) }.first
      return unread_call(source, match, root, fetch_default?(masked, match)) if match.begin(12)

      args, finish = match.begin(11) ? ["permit!", match.end(0)] : call_args(source, masked, match, 10)
      return unread_call(source, match, root, fetch_default?(masked, match)) if finish == :unreadable
      return nil unless args

      return Call.new(match.begin(0), nil, split_args(args), []) unless root
      return nil unless root.match?(/\A\w+\z/)

      spelling = unparsed_arg(source[match.begin(0)...finish]).gsub(/\(\s+/, "(").gsub(/\s+\)/, ")")
      Call.new(match.begin(0), root.to_sym, split_args(args), [], spelling, fetch_default?(masked, match))
    end

    # A call it cannot read: no fields, its root (a plain key, else rootless)
    # and its first line, shortened.
    def unread_call(source, match, root, default_root = nil)
      head = source[match.begin(0), UNREAD_SPELLING_LIMIT + 1]
      line = head.lines.first.to_s.strip.gsub(/\s+/, " ")
      line = "#{line[0, UNREAD_SPELLING_LIMIT]}..." if head.length > UNREAD_SPELLING_LIMIT && !head.include?("\n")
      Call.new(match.begin(0), root&.match?(/\A\w+\z/) ? root.to_sym : nil, [], [], nil, default_root, line)
    end

    # Whether a root lookup answers a request without the root: a `fetch` with
    # a default (an argument or a block), or a `[]` followed by `&.permit`,
    # which gets nil and permits nothing. `require` raises instead.
    #
    # A String root's group ends inside its quotes, so one may come first.
    def fetch_default?(masked, match)
      index = (4..9).find { |group| match.begin(group) }
      index && masked[match.end(index)...match.end(0)].match?(index < 7 ? /\A["']?\s*\]\s*&\./ : /\A["']?\s*(?:,|\)\s*\{)/)
    end

    # A call's argument text and where the call ends, or nil when there is
    # none; `[nil, :unreadable]` when a paren-less call's arguments cannot be
    # read (see bare_args_end). Parenthesised, that is the paren group. Without parentheses
    # it runs from the match to the end of the statement (bare_args_end),
    # less any trailing modifier.
    def call_args(source, masked, match, paren_group)
      return [group(source, match, paren_group), match.end(0)] if match.begin(paren_group)

      finish = bare_args_end(masked, match.end(0))
      return [nil, :unreadable] unless finish

      # The call ends where its arguments do, so a TODO quoting it never
      # quotes the modifier.
      args = source[match.end(0)...finish].sub(BARE_MODIFIER, "").rstrip
      args.empty? ? nil : [args, match.end(0) + args.length]
    end

    # Where a paren-less argument list ends: the first newline (or `;`)
    # outside brackets that does not follow a `,` or a `\` — Ruby's own rule
    # for continuing a command call onto the next line. A parenthesis means
    # a method call in the arguments, and the call is skipped as the
    # parenthesised form skips one; so are unbalanced brackets. Read on the
    # masked source, where string content cannot open a bracket.
    def bare_args_end(text, start)
      depth = 0
      last = nil
      index = start
      while index < text.length
        char = text[index]
        return nil if "()".include?(char)

        depth += 1 if "[{".include?(char)
        depth -= 1 if "]}".include?(char)
        return nil if depth.negative?
        break if depth.zero? && (char == ";" || (char == "\n" && !(last && ",\\".include?(last))))

        last = char unless char.match?(/\s/)
        index += 1
      end
      depth.zero? ? index : nil
    end

    # A rootless expect call — or, when its one key is a route param
    # (ROUTE_PARAM_KEY), a lookup with no fields at all, so it can neither
    # score toward the root nor be drafted as a field when the rootless calls
    # win.
    def expect_rootless_call(position, args)
      route = args.size == 1 && (key = scalar_key(args.first)) && ROUTE_PARAM_KEY.match?(key.to_s)
      route ? Call.new(position, nil, [], args) : Call.new(position, nil, args, [])
    end

    # The model's own envelope wins outright when one of the calls uses it
    # (`preferred`, derived like default_root): it is the envelope a Rails
    # form for the model sends, and the only way to root a
    # `require(:post).permit(*PERMITTED)` that has no field to score with.
    #
    # With no model to say which envelope is the form's, an envelope with a
    # parsed field beats the rootless calls, as any envelope always did: an
    # index action's `params.permit(:page, :per_page)` must not take the root
    # from a one-field `post_params` on a guess. An envelope with NO parsed
    # field — `expect(search: FILTERS)` — only beats rootless calls that have
    # none either: beside `params.permit(:title, :body)` it would root a draft
    # with nothing to declare, where master drafted title and body.
    #
    # Otherwise the candidate — an envelope, or, with a model that no
    # envelope matches, the rootless calls together (root nil) — declaring
    # the most distinct PARSED fields across its calls wins. Now that
    # the losers become TODOs rather than fields, "first seen" alone let an
    # index action's `require(:search).permit(:q)` win the root and push the
    # real `expect(post: [...])` into a TODO; and considering envelopes only
    # let that same search form beat a rootless `params.permit(:title, :body,
    # :published)` carrying the whole create body. Unparsable arguments
    # (`*PERMITTED`) count for nothing: they are not fields the draft can
    # declare.
    #
    # A tie goes to an envelope, then to the first seen in the source. The
    # envelope wins a tie because a rootless key beside one is usually a
    # route or query param: a one-field Rails 8 scaffold calls
    # `params.expect(:id)` in `set_post` above `params.expect(post: [:title])`.
    def choose_root(calls, preferred = nil, exclude = [])
      calls = calls.reject { |call| exclude.include?(call.root) }
      return preferred if preferred && calls.any? { |call| call.root == preferred }

      scores = calls.group_by(&:root).to_h do |root, same|
        fields = same.flat_map { |call| call.fields.filter_map { |arg| parse_arg(arg)&.at(1) } }.uniq.size
        [root, fields + (root && same.any?(&:unread) ? 1 : 0)]
      end
      scores = envelopes_first(scores) unless preferred
      best = scores.each_with_index.max_by { |(root, score), index| [score, root ? 1 : 0, -index] }
      best&.first&.first
    end

    # The model-less rule above: the rootless candidate is dropped when an
    # envelope has a parsed field, or when it has none itself.
    def envelopes_first(scores)
      envelopes = scores.except(nil)
      return scores if envelopes.empty?

      envelopes.values.max.positive? || scores.fetch(nil, 0).zero? ? envelopes : scores
    end

    # Fold one call into the scan: its fields when it shares the scan's root
    # (including both having none), a TODO otherwise — its arguments filed
    # under its own root, or as rootless keys, so the TODO says where they
    # belong rather than that they could not be read.
    def merge_call(result, call)
      return if call.unread && call.root != result.root

      if call.root == result.root
        result.default_roots |= [call.root] if call.default_root
        call.fields.each { |arg| classify_arg(result, arg) }
      elsif call.root
        result.other_envelopes[call.root] = (result.other_envelopes[call.root] || []) | [call.spelling]
      else
        result.rootless |= call.fields.map { |arg| unparsed_arg(arg) }
      end
      result.route_params |= call.route_params.map { |arg| unparsed_arg(arg) }
    end

    # A key the winning root drafts as a field is not also a TODO: beside
    # `expect(post: [:title, :group_id])`, a `Group.find(params.expect(:group_id))`
    # lookup or a rootless `params.permit(:group_id)` would otherwise say
    # "not a body field" about a field the draft declares. Only a bare key is
    # dropped: a shaped copy (`tags: [:z]` beside the envelope's `tags: [:a]`)
    # may carry sub-keys the drafted field lacks, and dropping its TODO would
    # lose them.
    def drop_drafted_todos(result)
      drafted = SHAPES.keys.flat_map { |shape| shape_keys(result, shape) }
      %i[route_params rootless].each do |member|
        result[member] = result[member].reject { |arg| drafted.include?(scalar_key(arg)) }
      end
    end

    # A key permitted in two shapes across actions is declared once — a
    # contract rejects a field declared twice — and how depends on whether
    # one shape accepts what the other is sent:
    #
    # - a nested hash and an array of hashes merge into the array of hashes,
    #   with the sub-keys of both: `key: [[:a]]` is expect's definitive
    #   spelling of the array of hashes that `key: [:a]` leaves ambiguous,
    #   and dropping the loser's sub-keys would reject the ones its action
    #   sends;
    # - an array of scalars and either hash shape accept disjoint input, so
    #   neither is drafted — picking one would reject what the other action
    #   sends — and the TODO names both;
    # - anything else goes to the richer shape (SHAPES is ordered richest
    #   first), the one at least one action demonstrably accepts: a scalar
    #   declaration would reject the hash or array that action is sent.
    def resolve_conflicts(result)
      SHAPES.keys.flat_map { |shape| shape_keys(result, shape) }.uniq.each do |key|
        shapes = SHAPES.keys.select { |shape| shape_keys(result, shape).include?(key) }
        next if shapes.size < 2

        result.conflicts << resolve_conflict(result, key, shapes)
      end
    end

    def resolve_conflict(result, key, shapes)
      merged = (HASH_SHAPES - shapes).empty?
      result.nested_arrays[key] |= result.nested[key] if merged
      if shapes.include?(:arrays) && shapes.intersect?(HASH_SHAPES)
        shapes.each { |shape| result[shape].delete(key) }
        result.undecided << key
        return "#{key} is permitted as #{listed_shapes(shapes)}, which accept different input — " \
               "drafted as #{shapes.size == 2 ? 'neither' : 'none of them'}; declare the shape its actions share"
      end

      shapes.drop(1).each { |shape| result[shape].delete(key) }
      "#{key} is permitted as #{listed_shapes(shapes)} — drafted as #{the_shape(shapes.first)}" \
        "#{merge_note(shapes) if merged}"
    end

    # A merge keeps the nested hash's sub-keys, so only a scalar is dropped.
    def merge_note(shapes)
      " with the nested hash's sub-keys merged in#{', dropping the scalar' if shapes.include?(:scalars)}"
    end

    def the_shape(shape)
      SHAPES[shape].sub(/\Aan? /, "the ")
    end

    def shape_keys(result, shape)
      keys = result[shape]
      keys.is_a?(Hash) ? keys.keys : keys
    end

    # "both a scalar and an array", "a scalar, a nested hash and an array of
    # hashes" — poorest first.
    def listed_shapes(shapes)
      names = shapes.reverse.map { |shape| SHAPES[shape] }
      names.size == 2 ? "both #{names.join(' and ')}" : "#{names[0..-2].join(', ')} and #{names.last}"
    end

    def classify_arg(result, arg)
      shape, key, sub_keys = parse_arg(arg)
      if shape.nil?
        result.unparsed |= [unparsed_arg(arg)]
      elsif sub_keys
        result[shape][key] = (result[shape][key] || []) | sub_keys
      else
        result[shape] |= [key]
      end
    end

    # One permit argument as `[shape, key]`, or `[shape, key, sub_keys]` for
    # the two hash shapes — nil when the conservative parser cannot read it,
    # including a nested list with any sub-key it cannot read. A word list
    # reads as the list it equals: `address: %i[city zip]` is a nested hash.
    def parse_arg(arg)
      arg = bracket_word_lists(arg)
      if (key = scalar_key(arg))
        [:scalars, key]
      elsif (match = ARRAY_ARG.match(arg))
        [:arrays, match[1].to_sym]
      elsif (match = NESTED_ARRAY_ARG.match(arg))
        nested_arg(:nested_arrays, match)
      elsif (match = NESTED_ARG.match(arg))
        nested_arg(:nested, match)
      end
    end

    # An empty list (`meta: [[ ]]`, `meta: [ , ]`) is unparsable too: it
    # would draft a `do end` block, which the DSL rejects.
    def nested_arg(shape, match)
      sub_keys = split_args(match[2]).map { |part| scalar_key(part) }
      [shape, match[1].to_sym, sub_keys] unless sub_keys.empty? || sub_keys.any?(&:nil?)
    end

    def unparsed_arg(arg)
      arg.gsub(/\s+/, " ")
    end

    def scalar_key(part)
      match = SCALAR_KEY.match(part)
      match && (match[1] || match[2] || match[3]).to_sym
    end

    # -- drafting -----------------------------------------------------------

    # model_name.param_key is the key Rails form helpers submit under and
    # `params.require` reads — `blog_post` for Blog::Post, where demodulizing
    # the class name gave `post` and an enforced draft 400'd every submit.
    def default_root(model)
      return model.model_name.param_key.to_sym if model.respond_to?(:model_name)

      model.name.demodulize.underscore.to_sym
    end

    def signature(root:, model:, actions: DEFAULT_ACTIONS)
      parts = ["permit_params #{actions.map(&:inspect).join(', ')}"]
      parts << "root: :#{root}" if root
      parts << "model: #{model.name}" if model
      # enforce: true rides along so that the flip (`mode: :enforce`, or deleting
      # the mode when the app is not monitoring) never leaves a lazy rule that
      # no before_action runs.
      parts << "enforce: true"
      parts << "mode: :monitor do"
      parts.join(", ")
    end

    def column_lines(columns)
      columns.map { |column| column_line(column) }
    end

    # One column's line in one rule — `column.rule` is :shared (a single
    # :create, :update rule), :create, or :update, which never requires
    # anything (see render). `column.listed` says the controller's own
    # permit call lists the column, which decides what a sensitive column
    # becomes.
    #
    # Names are emitted with Symbol#inspect, so a column called `first-name`
    # or `2fa_enabled` drafts as `:"first-name"` rather than as Ruby that
    # does not parse.
    def column_line(column)
      return "# TODO: #{column.name} #{omitted_note(column)}" if column.sensitive && !column.listed
      return array_column_line(column) if column.array

      return serialized_todo(column) if column.type == :serialized

      type = column.enum ? :string : COLUMN_TYPES[column.type]
      return "# TODO: #{column.name} (#{column.type}) has no contract type — #{AS_TEXT_ADVICE}" unless type
      return json_array_todo(column) if type == :json && column.array_default

      required = column.rule != :update && required_column?(column)
      line = "#{required ? 'required' : 'optional'} #{column.name.to_sym.inspect}, :#{type}"
      line += ", in: #{column.enum}.keys" if column.enum
      notes = [column.default, *column_todos(column)].compact
      notes.empty? ? line : "#{line} # #{notes.join('; ')}"
    end

    # A column the model reads through `serialize` or `store` holds text, but
    # the attribute is a Hash or an Array: a :string field would reject the
    # very value the model takes, so the shape is left for the app to declare.
    def serialized_todo(column)
      "# TODO: #{column.name} (serialized) is read through serialize/store, so the model takes a Hash or an " \
        "Array, not the column's text — declare it by hand: `:json` for an object, `array ..., of:` for a list"
    end

    # A PostgreSQL array column (`t.string :tags, array: true`) reports its
    # ELEMENT type as `type` and says it is an array through `array?`. Drafted
    # as a scalar, it would reject as invalid_type the very array it stores
    # the moment the draft is enforced. `of:` takes only a scalar type, so a
    # json/jsonb/hstore element type (an array of documents) is left as a
    # TODO, as is any element type with no contract type at all.
    def array_column_line(column)
      type = COLUMN_TYPES[column.type]
      unless type && type != :json
        advice = type ? DOCUMENT_ARRAY_ADVICE : TEXT_ARRAY_ADVICE
        return "# TODO: #{column.name} (#{column.type}[]) has no contract type — #{advice}"
      end

      required = column.rule != :update && required_column?(column)
      line = "array #{column.name.to_sym.inspect}, of: :#{type}#{', required: true' if required}"
      notes = [column.default, *column_todos(column), "TODO: declare length: — an array without one is unbounded"]
      "#{line} # #{notes.compact.join('; ')}"
    end

    # :json accepts only an object, but a json/jsonb column can as well hold
    # an array — and when its default is one, it does: drafted as :json, it
    # rejected as invalid_type, once enforced, what every client sends for
    # it. Whether the elements are scalars or objects the column cannot say,
    # so it is a TODO naming both declarations rather than a guess.
    def json_array_todo(column)
      name = column.name.to_sym.inspect
      "# TODO: #{column.name} (#{column.type}) defaults to an array, which :json refuses — declare it " \
        "`array #{name}, of: :string` (confirm the element type) or `array #{name} do ... end` for objects"
    end

    # A database default as the adapter reports it: the SQL literal "[]"
    # through Rails 8.0, possibly the cast Array after.
    def array_default?(default)
      default.is_a?(Array) || (default.is_a?(String) && default.lstrip.start_with?("["))
    end

    # Drafting from columns alone, a sensitive column is left out of the
    # fields — nothing says any client sends it — and named here instead.
    # The lock_version note says where to declare it in the rules actually
    # drafted: stale-update detection is an update's concern, so a split
    # :create rule points at the :update rule rather than at itself.
    def omitted_note(column)
      return STI_OMITTED if column.sensitive == :sti

      where = column.rule == :create ? "in the :update rule below" : "here"
      "is the optimistic-locking column — Rails increments it on every save; if your edit forms round-trip it " \
        "as a hidden field for stale-update detection, declare `optional #{column.name.to_sym.inspect}, :integer` #{where}"
    end

    STI_OMITTED = "is the STI inheritance column — assigning it changes the record's class, so no client should " \
                  "send it; if clients really pick the subclass, declare it with in: the allowed class names".freeze

    # The TODOs a drafted column line carries. A sensitive column the permit
    # call lists stays a field — omitting lock_version there would silently
    # switch off the stale-update detection the app wired up, the moment the
    # draft is enforced — but says why it deserves a second look.
    def column_todos(column)
      todos = []
      todos << "TODO: #{column.name} #{SCANNED_SENSITIVE.fetch(column.sensitive)}" if column.sensitive
      todos << enum_todo(column) if column.enum_integers
      todos << unread_todo(column) if column.unread
      todos.concat(hint_todos(column))
    end

    # Hints about what a contract cannot say for a column, so a reviewer
    # sees them before the draft is enforced. Comments only.
    def hint_todos(column)
      todos = []
      if column.type == :decimal && column.precision
        todos << "TODO: decimal(#{column.precision},#{column.scale || 0}): the contract does not bound precision; " \
                 "a Postgres app may 500 on overflow"
      end
      if RAILS_REQUEST_KEYS.include?(column.name.to_s)
        todos << "TODO: #{column.name} is also a Rails request key — if this contract is rootless (root: false) " \
                 "the router's value collides with it"
      end
      if JSON_TYPES.include?(column.type)
        todos << "TODO: #{column.name} (#{column.type}): a :json field accepts an object only, not an array"
      end
      todos
    end

    RAILS_REQUEST_KEYS = %w[controller action format authenticity_token].freeze
    JSON_TYPES = %i[json jsonb].freeze

    SCANNED_SENSITIVE = {
      locking: "is the optimistic-locking column — kept because the permit call lists it: an edit form that " \
               "round-trips it is how Rails detects a stale update; never give it a default:",
      sti: "is the STI inheritance column — kept because the permit call lists it, but assigning it changes the " \
           "record's class: restrict it with in: the subclass names a client may pick"
    }.freeze

    # Rails assigns an enum its stored integer too (`status: 1` from a JSON
    # client), but a :string field passes that on as "1" — which in: rejects,
    # and which Rails' enum rejects as well, so admitting it also means mapping
    # it back to its key. Left as a TODO rather than drafted: forms, the
    # common client, send the key. Only for an enum that stores Integers — a
    # string-backed one has no second spelling to admit.
    #
    # The transform is spelled out because the obvious one is wrong: with
    # `key(v.to_i) || v`, "shipped".to_i is 0, so a NAME became the first
    # key. Integer(v, exception: false) is nil for a name, which key() maps
    # to nil. The type guard accepts this in: only beside a transform:.
    def enum_todo(column)
      "TODO: Rails also assigns the stored integers (#{column.name}: 1) — if API clients send them, add " \
        "#{column.enum}.values.map(&:to_s) to in: and map them back to keys with " \
        "transform: ->(v) { #{column.enum}.key(Integer(v, exception: false)) || v }"
    end

    def unread_todo(column)
      "TODO: could not read what the model adds to #{column.name} (#{column.unread}) — check its enum and " \
        "default by hand"
    end

    # NOT NULL without a database default is the only case a client truly
    # must send the field. A database default is deliberately NOT copied into
    # the contract as `default:` — a contract default is injected on every
    # request that omits the field, which would overwrite columns on partial
    # updates; the database already handles creation.
    def required_column?(column)
      return false if column.null || column.assigned
      return false unless column.default.nil?

      !column.default_function
    end

    # Scanned names are emitted with Symbol#inspect, not as `:#{name}`: a
    # string-keyed `permit("2fa")` scans to a name that is not a bare symbol
    # literal, and `:2fa` would make the whole draft a SyntaxError.
    def scanned_lines(scan, columns, model: nil)
      lines = scan.scalars.map { |name| scanned_scalar_line(name, columns) }
      lines += scan.arrays.map do |name|
        "array #{name.to_sym.inspect}, of: :string " \
          "# TODO: confirm the element type, and declare length: — an array without one is unbounded"
      end
      scan.nested.each { |name, keys| lines += nested_lines(name, keys, model: model) }
      scan.nested_arrays.each { |name, keys| lines += nested_array_lines(name, keys) }
      lines + scan_todo_lines(scan)
    end

    # Each TODO says why the scan did not draft it: a parsed argument that
    # belongs outside this contract is not one the parser failed to read.
    def scan_todo_lines(scan)
      # Array()/to_h: a Scan built by hand before these members existed leaves them nil.
      Array(scan.conflicts).map { |conflict| "# TODO: #{conflict}" } +
        scan.unparsed.map { |arg| "# TODO: could not parse from the permit call: #{arg}" } +
        Array(scan.default_roots).map { |root| default_root_todo(root) } +
        Array(scan.unread).map { |call| "# TODO: could not read this params call; declare its fields by hand: #{call}" } +
        scan.other_envelopes.to_h.flat_map do |root, spellings|
          spellings.map { |spelling| "# TODO: belongs to another envelope (#{root}): #{spelling}" }
        end +
        Array(scan.route_params).map { |arg| route_param_todo(scan, arg) } +
        Array(scan.rootless).map { |arg| "# TODO: outside the #{scan.root} envelope, so not in this contract: #{arg}" }
    end

    # `params.fetch(:user, {}).permit(...)` and `params[:user]&.permit(...)`
    # answer a request with no `user` key, which a contract with a root cannot.
    def default_root_todo(root)
      "# TODO: legacy accepted a request without `#{root}` (a `fetch` default or `&.permit` answered it); " \
        "a root: contract answers 400 for it"
    end

    # Only a bare key is a route or query param; an array or hash an expect
    # call spells beside its envelope is body input this root cannot reach.
    # A rootless call's keys (`rootless`) get the neutral wording whatever
    # their shape: beside an envelope they may be a filter or a whole body.
    def route_param_todo(scan, arg)
      return "# TODO: route or query param, not a body field: #{arg}" if scalar_key(arg)
      return "# TODO: outside the #{scan.root} envelope, so not in this contract: #{arg}" if scan.root

      "# TODO: sent beside another envelope, so not in this contract: #{arg}"
    end

    def scanned_scalar_line(name, columns)
      column = columns && columns[name.to_s]
      return column_line(column) if column

      field = "optional #{name.to_sym.inspect}, :string"
      return "#{field}, virtual: true # TODO: not a database column — confirm the type" if columns

      "#{field} # TODO: confirm the type"
    end

    # `permit(addresses_attributes: [...])` cannot say whether it permits one
    # hash or many; the model can. When the key is a collection's nested
    # attributes (has_many + accepts_nested_attributes_for), fields_for
    # sends its records as `{"0" => {...}, "1" => {...}}`, which a nested
    # block reads as unknown keys and silently drops, and an `array ... do`
    # field reads as the records it encodes. A has_one's stay a nested block.
    def nested_lines(name, keys, model: nil)
      return nested_array_lines(name, keys) if collection_attributes?(model, name)

      ["optional #{name.to_sym.inspect} do # TODO: drafted from `#{name}: [...]` — " \
       "if this is an array of hashes, use `array #{name.to_sym.inspect} do`"] +
        sub_field_lines(keys) +
        ["end"]
    end

    def collection_attributes?(model, name)
      base = name.to_s.delete_suffix("_attributes")
      return false if base == name.to_s || !model.respond_to?(:reflect_on_association)

      model.reflect_on_association(base.to_sym)&.collection? || false
    end

    # No TODO on the kind here, unlike nested_lines: `params.expect` spells an
    # array of hashes `#{name}: [[...]]`, which says definitively what the
    # equivalent permit call (`#{name}: [...]`) leaves ambiguous.
    def nested_array_lines(name, keys)
      ["array #{name.to_sym.inspect} do"] + sub_field_lines(keys) + ["end"]
    end

    def sub_field_lines(keys)
      keys.map { |key| "  optional #{key.to_sym.inspect}, :string # TODO: confirm the type" }
    end

    HEADER = "# Drafted by permittable:generate — review the TODOs, then deploy: monitor\n" \
             "# mode reports violations (instrumentation + log) without rejecting requests.\n" \
             "# To enforce, change `mode: :monitor` to `mode: :enforce`.\n".freeze

    UPDATE_NOTE = "# :update has nothing required — a PATCH sends only the fields it changes.\n".freeze

    # One rule, unless a column made something `required`: that is true of a
    # create, but an update carrying only the edited field would be rejected
    # for everything it left out. So the update gets its own rule — the same
    # fields, every one optional.
    #
    # `lines` drafts the body for one rule (see DraftColumn#in_rule), so
    # each rule is drafted rather than edited from another's text. The
    # single-rule body and the :update body differ exactly when some column
    # was drafted `required`, which is the test for splitting.
    #
    # Every drafted line is a declaration or a `# TODO` comment. A body of
    # comments only — a model whose sole columns are `type` and
    # `lock_version`, or have no contract type — would be a rule declaring
    # no field, which raises `a contract must declare at least one field`
    # when pasted. There is then nothing loadable to draft: nil, as for no
    # knowledge at all, which the rake task already skips.
    #
    # An action in `except` is dropped from the rule that declares it, and a
    # rule left with no action is dropped: excepting :create from a split
    # draft leaves the :update rule as drafted, with nothing required.
    def render(root:, model:, except: [], &drafted)
      lines = ->(rule) { root ? drafted.call(rule) : without_router_keys(drafted.call(rule)) }
      shared = lines.call(:shared)
      return nil if shared.all? { |line| line.start_with?("#") }

      update = lines.call(:update)
      rules = shared == update ? [[DEFAULT_ACTIONS, shared]] : [[%i[create], lines.call(:create)], [%i[update], update]]
      skipped = except.map(&:to_sym)
      rules = rules.filter_map { |actions, body| [actions - skipped, body] unless (actions - skipped).empty? }
      return nil if rules.empty?

      bodies = rules.map do |actions, body|
        "#{one_line(signature(root: root, model: model, actions: actions))}\n" \
          "#{body.map { |line| "  #{one_line(line)}\n" }.join}end\n"
      end
      HEADER + bodies.join("\n#{UPDATE_NOTE}")
    end

    # A rootless contract cannot declare the router's keys (permit_params
    # raises at class load: Rails puts the route's value there, never the
    # client's), so a top-level `action` or `controller` column or permitted
    # key becomes a TODO, with the block it opens (a nested opener may carry
    # a trailing TODO comment), rather than a draft that raises when pasted.
    # `format` is not refused, so it stays a field.
    ROUTER_KEY_LINE = /\A\w+ :"?(#{Permittable::REFUSED_ROOTLESS_KEYS.join('|')})"?(?=[ ,]|\z)/

    def without_router_keys(body)
      skipping = false
      body.filter_map do |line|
        if skipping
          skipping = line != "end"
          next
        end
        match = ROUTER_KEY_LINE.match(line)
        next line unless match

        skipping = line.match?(/\sdo(?:\s+#.*)?\z/)
        "# TODO: #{match[1]} is a router key — a rootless contract cannot declare it; " \
          "wrap the fields in root: or rename the param"
      end
    end

    # Every drafted line passes through here, the one place text from the
    # database or the app (a column name in a TODO) meets a comment. A line
    # break in it would end that comment and leave the rest as live Ruby for
    # whoever pastes the draft. Ruby's lexer ends a comment at "\n" only (a
    # lone "\r", "\v", "\f", U+0085, U+2028/9 and NUL stay inside it), but an
    # editor or terminal shows "\r" as a break too, so it goes as well. A name
    # inside a quoted literal is already escaped by `inspect`, with no raw
    # break left.
    def one_line(line)
      line.gsub(/\r\n|[\r\n]/, " ")
    end
  end
end
