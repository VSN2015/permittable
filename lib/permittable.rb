# Before active_support: on activesupport <= 7.0.8.4, requiring it raises
# NameError (ActiveSupport::LoggerThreadSafeLevel::Logger) unless `logger` is
# already loaded, because concurrent-ruby 1.3.5 stopped requiring it for them.
# One stdlib require makes `require "permittable"` work on every activesupport
# version the gemspec claims, whatever the host's own boot order.
require "logger"

require "active_support"
require "active_support/concern"
require "active_support/notifications"
require "active_support/hash_with_indifferent_access"
require "active_support/core_ext/hash/indifferent_access" # nested plain Hashes inside HWIA.new
require "active_support/core_ext/class/attribute"
require "active_support/core_ext/object/deep_dup" # authored default:/example: values are copied before freezing
require "active_support/core_ext/string/inflections"
require "active_support/core_ext/string/filters"
# cast_datetime names ActiveSupport::TimeWithZone, which activesupport does not
# load by default. A Rails app has it via active_support/time at boot; a
# standalone host (a Contract validating a webhook payload or a job argument)
# has nothing that loads it, and every :datetime cast raised NameError there.
#
# The Time core extensions come with it, and are not optional: TimeWithZone is
# present but not self-sufficient. Converting one goes through
# TimeZone#utc_to_local, which calls Time#sec_fraction — defined in
# core_ext/time/calculations, which time_with_zone.rb does not itself require.
# Without this line a real TimeWithZone raises NoMethodError in a bare host on
# activesupport 8.1, having merely traded one crash for another.
require "active_support/core_ext/time/calculations"
require "bigdecimal"
require "date"
require "time"
require "uri" # URI::MailTo::EMAIL_REGEXP backs the :email format preset

require "permittable/version"
require "permittable/error_envelope"
require "permittable/deep_copy"
require "permittable/column_guard"
require "permittable/filter_parameter_registry"

# Declarative, typed params contracts — what strong parameters would be if it
# also knew types, bounds, defaults, and why a request was bad. Strong
# parameters (and Rails 8's `params.expect`) only answer "which keys may
# pass"; a Permittable contract additionally casts each field, validates it,
# applies defaults, and turns every failure into a machine-readable 422 — and,
# because the contract is class-level data rather than code inside the action,
# it is introspectable (`permittable_contracts`) and can be checked against a
# model's schema at class-load time.
#
#   class UsersController < ApplicationController
#     include Permittable
#
#     permit_params :create, :update, root: :user, model: User do
#       required :name,  :string,  length: 1..80, normalize: :squish
#       required :email, :string,  format: URI::MailTo::EMAIL_REGEXP, normalize: :email
#       optional :age,   :integer, in: 18..120
#       optional :ssn,   :string,  sensitive: true
#       optional :plan,  :string,  in: %w[free pro], default: "free"
#       array    :tag_names, of: :string, length: 0..10, virtual: true
#       optional :metadata,  :json,    max_depth: 3, length: 0..32
#       optional :address do
#         required :city, :string
#         optional :zip,  :string, format: /\A\d{5}\z/
#       end
#     end
#
#     def create
#       user = User.create!(permitted_params) # cast, validated, defaulted
#     end
#   end
#
# THE LAST MATCHING RULE WINS: contracts are configuration, so a base
# controller's catch-all (a rule declared with no actions) is overridden by a
# later action-specific declaration in a subclass. Rules accumulate via
# reassignment, never mutation, so subclasses inherit copy-on-write.
#
# Schema-drift guard — the reason `model:` exists. Every non-virtual scalar
# field is checked against the model's columns when the macro runs, i.e. at
# controller class load. Production eager-loads controllers, so a column
# dropped by a migration fails the deploy, not the request; the error carries
# a copy-paste migration hint. Fields not backed by a column
# (password_confirmation, terms flags) opt out with `virtual: true`; nested
# and array fields are implicitly virtual. When the schema is unreachable
# (db:create, assets:precompile) the check skips. In CI, one
# `Rails.application.eager_load!` spec exercises every contract in the app.
#
# REUSING FIELDS — `Permittable.fields { ... }` builds a FieldGroup, a frozen
# reusable field list, and the builder's `use` verb splices one in wherever
# fields are declared (a contract, a nested block, another group). `use G,
# optional: true` relaxes every spliced field, which is how an update contract
# reuses a create contract; `only:`/`except:` select a subset. Because a group
# is built by the same builder, its declarations are validated once, at the
# group. See FieldGroup.
#
# Validation is LAZY: it runs on the first `permitted_params` call, so an
# action that never reads params never pays. `enforce: true` installs the
# check as a before_action instead (reject before the action body runs).
#
# MONITOR MODE — the rollout switch. `mode: :monitor` on a rule (or
# `Permittable.mode = :monitor` app-wide; a rule's own mode: wins) runs the
# full pipeline but REPORTS violations instead of rejecting: the same
# "invalid_parameters.permittable" event fires (payload mode: :monitor),
# the logger warns, and permitted_params returns the client's values as
# sent — no casts, no defaults, no transforms — but only under the keys the
# contract declares, so a violation cannot unlock an undeclared column (a
# missing root: passes an empty hash).
# Monitor rules validate eagerly in the before_action regardless of
# enforce:, because telemetry must not depend on the action calling
# permitted_params — legacy actions still reading `params` directly are
# exactly the ones being monitored — and monitoring can never halt the
# request. `permittable_violations` reads the recorded details ([] when
# the request was clean).
#
# THE :json FIELD — the deliberate hole. A json/jsonb column exists precisely
# so its contents need no schema, and until it was declarable a contract could
# only drop that key (strong parameters spells it `permit(metadata: {})`).
# `optional :metadata, :json` passes an arbitrary Hash through untouched —
# keys are neither filtered nor cast, and `unknown:` does not descend into it
# — while still letting the contract bound the shape it refuses to describe:
# `length:` caps the top-level key count, `max_depth:` caps container nesting
# (arrays count as a level), and `validate:`/`transform:` see the whole hash.
# Anything that is not a Hash is `invalid_type`, and the field still maps onto
# a column for the drift guard.
#
# Coercion is deliberately STRICT — ActiveModel::Type is not used, because its
# casts are lenient by design ("abc".to_i == 0, Boolean.cast("abc") == true)
# and silently corrupting untrusted input is exactly what a contract must not
# do. A value the type cannot faithfully represent is a violation, not a
# guess. nil and "" are both treated as ABSENT (the query-param convention):
# absent optional fields are OMITTED from the result (so partial updates never
# nil-out columns), absent required fields violate, and `default:` fills
# absence. `normalize:` runs BEFORE that rule rather than inside the cast, so
# there is exactly one reading of absence and a value that normalizes to empty
# ("   " under :squish) cannot satisfy a required field by becoming "". An
# authored `default:`/`example:` is stored as the contract reads it —
# normalized and cast, so `default: "18"` on an :integer is 18, and an
# array's read by the request walker itself. The exceptions: a field
# declaring `transform:` stores its default exactly AS AUTHORED, never
# cast — `transform:` never runs on a default either (see OUTPUT RESHAPING),
# so author such a default already in the shape the action should receive —
# and a `:json` field's is always stored as the walker reads a request's hash
# (indifferent access, String keys; `transform:` or not), except that a
# `:json` `example:` is stored as authored (in that same shape), whatever a
# mutating `validate:` did to the copy it was checked on.
# An `example:` is cast either way and never transformed: it documents what a
# client sends. Either way it is deep-frozen on a copy, and each request gets its own deep
# copy, so no request can corrupt it for the next.
#
# `nullable: true` splits that rule in two for one field, which is how a PATCH
# clears a column: a key the client never sent stays absent (defaults apply,
# required violates), but a key sent EMPTY (JSON null, or "" from a form) is an
# explicit null and yields nil in the result — ahead of any `default:`, and
# without casting or checking a value that isn't there. It reads on arrays and
# nested blocks too (the array/object itself may be null, never its elements),
# and `default: nil` — legal only on a nullable field — gives the PUT reading
# where absence also means clear.
#
# Failures raise Permittable::InvalidParameters, rescued (on a real
# controller) into the shared ErrorEnvelope shape with `details:` entries of
# `{ param: "user.address.zip", code: "format" }`; a missing `root:` key
# renders 400, field violations 422. Every violation also instruments
# "invalid_parameters.permittable" so failures can be dashboarded.
#
# Violation MESSAGES stay machine-first (the code is the contract), but a
# field can attach human-readable copy with `message:` — one String for every
# code (`message: "must be a valid email"`) or a Hash per code
# (`message: { missing: "is required", format: "must be a valid email" }`).
# A resolved message rides into the detail entry as `message:` and replaces
# the "(code)" rendering in the exception's summary line; codes without a
# message keep the bare shape, so nothing changes for contracts that don't
# opt in. `violate!` in finalize accepts the same via `message:`.
#
# `sensitive: true` registers the field name with
# Permittable.filter_parameter_registry (swappable — a host gem can point it
# at its own registry), consulted at filter time by the proc
# Permittable::Railtie appends to `config.filter_parameters`. The name is
# ALSO published to that Railtie by name (see register_sensitive_parameter),
# because a proc filter can only redact String values — ActiveSupport dups
# the value and expects in-place mutation, and never calls the proc at all
# for a Hash — so a name in config.filter_parameters is what covers an
# :integer field or a sensitive nested block.
# Permittable::Railtie appends to `config.filter_parameters`. On a nested or
# array field it CASCADES to every field inside, because Rails' filtering
# asks about the leaf key it is looking at rather than the path to it; a
# sub-field opts out with `sensitive: false`, since matching is a substring
# match and a generic cascaded name would redact half the app's logs. The
# cascade is resolved onto the field data at class load — see
# ContractBuilder#cascade_sensitive.
#
# OUTPUT RESHAPING — the safe replacement for params-mutating before_actions.
# Two layers, both operating on the validated COPY (the request's `params` is
# never touched):
#   * `transform:` (scalar and array fields) — a callable applied AFTER cast
#     and validation to reshape that field's output, e.g.
#     `transform: ->(v) { v.split(",") }` turns a validated delimited String
#     into an Array. Runs only on request-supplied values: absent fields stay
#     absent, and a `default:` is handed out exactly AS AUTHORED — validated
#     against the field's own contract at class load (as any default is), but
#     neither cast nor transformed (a `:json` field's is read as a request's
#     hash is, indifferent with String keys, but no more than that) — so a
#     request sending a field's default gets the transformed value, a
#     request omitting it the untransformed one.
#     Author a default already in the shape the action should receive:
#     `transform: ->(v) { v.to_i }, default: 25` on a :string field hands both
#     paths the Integer 25. A field with no `transform:` still gets its
#     default cast (see the module-level default:/example: paragraph above).
#   * `finalize do |p| ... end` (once per contract) — runs after every field
#     validated cleanly, receives the result hash, and must return the
#     (possibly restructured) Hash: combine parallel fields, build value
#     objects, drop scaffolding keys. It executes on a bare runner — NOT the
#     controller — so contracts stay pure data + pure functions; the only
#     extra vocabulary is `violate!(param, code)`, which records one violation
#     and halts the block immediately (the whole contract then fails as a
#     normal 422), making finalize double as the cross-field validation seam
#     ("ends_at after starts_at").
#
# Naming note: some legacy stacks (InheritedResources) define their own
# `permitted_params`; don't include both on one controller.
module Permittable
  extend ActiveSupport::Concern

  LABEL = "Permittable".freeze
  SCALAR_TYPES = %i[string integer float decimal boolean date datetime file].freeze
  # An upload, as multipart params carry it. It is a scalar in strong params'
  # sense (an upload object is permitted), but it is never cast, and a
  # request's String can never be one.
  FILE_TYPE = :file
  # Not a scalar: an opaque hash whose shape is deliberately undeclared, for
  # the json/jsonb column a contract has to be able to carry.
  JSON_TYPE = :json
  UNKNOWN_MODES = %i[ignore log error].freeze
  MODES = %i[enforce monitor].freeze
  ERROR_FORMATS = %i[envelope problem].freeze
  # A Permittable.audit_ignore entry: a controller path the way Rails names
  # it (lowercase, `/`-separated — "active_storage/direct_uploads"),
  # optionally followed by "#action".
  AUDIT_IGNORE_ENTRY = %r{\A[a-z0-9_]+(?:/[a-z0-9_]+)*(?:#\w+)?\z}
  # The keys the audit lists the routes it cannot read per action under (see
  # Audit.unaudited_entries). audit_ignore accepts exactly these as well, so
  # an app can accept the risk of such a route.
  UNAUDITED_KEYS = { controller: "(dynamic :controller)", endpoint: "(endpoint)" }.freeze
  # Rails merges routing bookkeeping into params; a top-level (root: false)
  # unknown-keys check must not flag them.
  ROUTING_KEYS = %w[controller action format].freeze
  # Nor the keys an ordinary form POST carries — the CSRF token, the verb
  # override, the encoding probe, and the submit button's name: `commit` from
  # f.submit/submit_tag, `button` from f.button/button_tag (which render
  # <button name="button">, so a browser sends `button=` even with no
  # value). Without this `unknown: :error` was unusable outside a JSON API:
  # every browser form failed on the framework's own keys rather than on
  # anything the client got wrong. Exempt from the CHECK only: monitor mode's
  # pass-through keeps declared keys alone, so it carries none of them (a
  # legacy action may still read `_method` from `params`).
  #
  # The click point of an image submit (image_submit_tag, which has no name
  # of its own to exempt) is a form key too, but not a fixed one: `x` and `y`,
  # or `<name>.x` and `<name>.y`, as a PAIR of digits. See
  # permittable_image_submit_keys.
  FORM_KEYS = %w[authenticity_token _method utf8 commit button].freeze
  # ROUTING_KEYS/FORM_KEYS name where the keys come FROM; this names what is
  # DECIDED with them, which is what the call sites care about.
  UNCHECKED_TOP_LEVEL_KEYS = (ROUTING_KEYS + FORM_KEYS).freeze
  # Monitor mode's filter returns this for a value it leaves out (nil is a
  # value it keeps).
  MONITOR_DROP = Object.new.freeze
  # What a rootless controller contract may not declare: the route's value
  # always replaces the client's. `format` is left out on purpose: a route's
  # `format:` default fills such a field, which the OpenAPI export documents.
  REFUSED_ROOTLESS_KEYS = %w[controller action].freeze
  # The param a non-object JSON body is reported under (see permittable_non_object_body?).
  NON_OBJECT_BODY = "(body)".freeze
  # Rails' date_select, datetime_select and time_select submit ONE value as
  # several keys, each named for its position: `starts_on(1i)` the year,
  # `(2i)` the month, `(3i)` the day, `(4i)` the hour, `(5i)` the minute and
  # `(6i)` the second. Strong parameters passes them through for
  # `permit(:starts_on)` and ActiveRecord assembles them. A contract read
  # only `starts_on`, so such a form lost its date (silently, under the
  # default `unknown: :ignore`) and a required one was always missing. A
  # :date or :datetime field now reads its parts as its own value (see
  # permittable_read_date_parts); this is how many parts each type has.
  DATE_PARTS = { date: 3, datetime: 6 }.freeze
  # One part, as a select sends it: an unsigned decimal integer.
  DATE_PART_FORMAT = /\A\d+\z/
  # The field kinds that can hold ParamsWrapper's copy of a body — a hash. A
  # rootless contract declaring the wrapper key as one of these reads the
  # copy deliberately, so it is kept (see permittable_drops_wrapper_copy?).
  WRAPPER_CONTAINER_KINDS = [:nested, JSON_TYPE].freeze
  # A log line and an exception message are PROSE, written for a person. They
  # list at most this many names and count the rest, so one request cannot
  # write a megabyte of them. The machine-readable channels — a violation's
  # `details` and the instrumentation payload — stay complete; only the
  # sentence is bounded.
  PROSE_LIST_LIMIT = 10
  # ...and each name it does list is truncated. Capping the COUNT alone still
  # let ONE 1 MB key name write the 1 MB log line the cap exists to prevent.
  PROSE_ITEM_LIMIT = 120
  # ...and a name that could break the sentence out of its line is escaped.
  # The names are client-sent, and bounding their length escaped nothing: a
  # key of "x\nE, [...] ERROR -- : ..." wrote a second, forged log entry.
  # The set is, by Unicode property:
  # - every control character (Cc: C0, DEL and C1 — C1 because U+0085 is
  #   NEL, a line break to many readers, and U+009B is the 8-bit CSI that
  #   starts a terminal escape);
  # - U+2028/U+2029 (Zl, Zp), the separators a JSON-lines or JavaScript
  #   reader splits a line on;
  # - every format character (Cf): the bidi embeddings, overrides and
  #   isolates, which can visually reorder a line and so move text across
  #   the closing quote of an escaped name, and the zero-width and marker
  #   characters (U+200B, U+200E/U+200F, U+061C, U+FEFF, ...), which make
  #   two different names print identically;
  # - every space but U+0020 (Zs), so a no-break or ideographic space
  #   cannot make "x,<NBSP>y" pass for the ", " between two names.
  PROSE_UNSAFE = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Zs}&&[^ ]]/
  # A name is also quoted when it merely LOOKS like prose structure. These
  # characters print as they are — only the quoting marks them:
  # - Unicode's own Quotation_Mark property, rather than a hand-picked list:
  #   it already covers the plain and fullwidth `"`, every curly quote and
  #   guillemet (Pi/Pf), AND the CJK corner brackets U+300C/U+300D, which
  #   are real quotation marks in Japanese and Chinese text but are punctuation
  #   category Ps/Pe, not Pi/Pf, so a Pi/Pf-only check missed them;
  # - the list separator, or a fullwidth, small, ideographic or small-form-
  #   ideographic comma (the last, U+FE51, is U+3001's small-form sibling,
  #   the way U+FE50 is the plain comma's), could pass for the ", " between
  #   two names;
  # - a name that begins "and N more" (matched case-insensitively — "And"/
  #   "AND" reads identically once rendered) could pass for the overflow
  #   count. This still only catches the literal word: a homoglyph
  #   substitution such as Cyrillic "а" for Latin "a" is not detected, and
  #   no Unicode confusable-detection is attempted here — see CHANGELOG.
  PROSE_AMBIGUOUS = /\p{Quotation_Mark}|[\u{FF0C}\u{FE50}\u{3001}\u{FE51}]|, |\A(?i:and \p{Nd}+ more)/
  # \n, \r and \t, which a person recognises, get their short escape; any
  # other unsafe character is \uXXXX, which JSON, JavaScript and Ruby all
  # read the same way. The quote and backslash are escaped too, but only
  # inside an escaped (quoted) name, where they would otherwise be ambiguous.
  PROSE_ESCAPES = { "\n" => '\n', "\r" => '\r', "\t" => '\t', '"' => '\"', "\\" => '\\\\' }.freeze
  # How much of a name the prose ever reads. Every character the rendering
  # could show lies inside it even when each one is a 4-byte sequence in a
  # binary key, so a 1 MB name is converted and scanned no further than this.
  PROSE_SCAN_LIMIT = PROSE_ITEM_LIMIT * 4

  # The single proc Permittable::Railtie appends to config.filter_parameters.
  # Declared with an optional third parameter so its own arity is -3 and Rails
  # passes `original_params`; the registry's callable is then invoked by ITS
  # arity, so both the 2- and 3-argument proc-filter shapes Rails accepts work
  # as a swapped-in registry's #to_proc.
  FILTER_PARAMETER_PROC = lambda do |key, value, original = nil|
    inner = filter_parameter_registry.to_proc
    inner.arity == 2 ? inner.call(key, value) : inner.call(key, value, original)
  end.freeze

  # Named `format:` presets — the regexps every app writes by hand, defined
  # once. A preset carries something a hand-written Regexp cannot: the JSON
  # Schema `format` keyword the ecosystem understands, so an exported schema
  # says `"format": "uuid"` and not only a wall of pattern.
  #
  # :email is deliberately URI::MailTo::EMAIL_REGEXP itself, the regexp Rails
  # apps already paste into their contracts, so adopting the preset cannot
  # change which addresses an endpoint accepts. The rest avoid flags and
  # Ruby-only constructs (no \h, no /i) so they translate to ECMA-262 and
  # export as a real `pattern` rather than an x-permittable-pattern
  # extension. :url and :hostname are shape checks, not reachability
  # guarantees.
  FORMATS = {
    email: { pattern: URI::MailTo::EMAIL_REGEXP, json: "email" }.freeze,
    uuid: { pattern: /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/,
            json: "uuid" }.freeze,
    url: { pattern: %r{\Ahttps?://[^\s/?\#]+[^\s]*\z}, json: "uri" }.freeze,
    slug: { pattern: /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/ }.freeze,
    hostname: { pattern: /\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*\z/,
                json: "hostname" }.freeze
  }.freeze

  NORMALIZERS = {
    squish: ->(v) { v.squish },
    strip: ->(v) { v.strip },
    downcase: ->(v) { v.downcase },
    upcase: ->(v) { v.upcase },
    email: ->(v) { v.strip.downcase }
  }.freeze

  @registry_mutex = Mutex.new

  class << self
    # Duck-typed sink for `sensitive:` field names (#add / #include? /
    # #to_proc / #reset!). Swappable so a host gem can pool registrations into
    # its own registry (concerns_on_rails does exactly this).
    def filter_parameter_registry
      @filter_parameter_registry || @registry_mutex.synchronize do
        @filter_parameter_registry ||= FilterParameterRegistry.new
      end
    end

    # Swapping registries must not un-redact anything. Contracts that loaded
    # BEFORE the swap registered on the outgoing registry, and after the swap
    # nothing consults it any more — so its entries are carried into the new
    # one, which is the mirror image of the bug that made the proc late-bound
    # in the first place. Validated here rather than at filter time: a
    # registry with no #to_proc used to be silently never consulted, and
    # late-binding it would instead raise NoMethodError on every request.
    def filter_parameter_registry=(registry)
      unless registry.nil? || registry.respond_to?(:to_proc)
        raise ArgumentError,
              "#{LABEL}: filter_parameter_registry must respond to #to_proc (got #{registry.class})"
      end

      @registry_mutex.synchronize do
        previous = @filter_parameter_registry
        @filter_parameter_registry = registry
        next unless registry && previous.respond_to?(:names) && registry.respond_to?(:add)

        previous.names.each { |name| registry.add(name) }
      end
      registry
    end

    # The proc Permittable::Railtie appends to config.filter_parameters.
    #
    # It resolves the registry at FILTER time rather than closing over
    # whichever instance existed at boot. Rails runs railtie initializers
    # BEFORE config/initializers, so an app or host gem that swaps the
    # registry — the pooling the writer exists for — necessarily does so
    # after the Railtie has already appended its proc. A proc bound to the old
    # instance would go on consulting an empty registry and silently redact
    # nothing, while `sensitive:` fields registered themselves in the new one.
    #
    # One frozen object for the life of the process, so the Railtie's
    # idempotence check (include? before <<) holds across repeated initializer
    # runs with no memo to synchronise.
    def filter_parameter_proc
      FILTER_PARAMETER_PROC
    end

    # Every `sensitive:` registration, published to whatever is listening.
    #
    # A proc filter cannot be the whole mechanism: ActiveSupport's
    # ParameterFilter dups the value and expects in-place mutation, so a proc
    # can only redact Strings — and it is never even CALLED for a Hash value,
    # because ParameterFilter checks `value.is_a?(Hash)` first and recurses.
    # So `optional :pin, :integer, sensitive: true` and `sensitive:` on a
    # nested block both logged in the clear. What redacts any value type is a
    # NAME in config.filter_parameters, which only Rails can be told about —
    # hence a sink, installed by Permittable::Railtie, rather than Rails
    # knowledge in this file or in the registry.
    def register_sensitive_parameter(name)
      filter_parameter_registry.add(name)
      # Normalized the way the registry normalizes, so the name a sink sees is
      # the same whether it arrives here or through on_sensitive_parameter's
      # replay of #names — otherwise a sink deduplicating by value would hold
      # both :ssn and "ssn".
      name = name.to_s.downcase
      unless name.empty?
        # sensitive_parameter_sinks is the same process-global Array
        # on_sensitive_parameter appends to under @registry_mutex. Reading it
        # here without that lock is an unsynchronized concurrent mutation
        # during iteration on any Ruby without a GVL — a thread class-loading
        # a sensitive: true contract can race a thread installing a sink.
        @registry_mutex.synchronize { sensitive_parameter_sinks.dup }.each { |sink| sink.call(name) }
      end
      nil
    end

    # Install a sink. It is replayed over the names already registered, since
    # a contract can be declared before the Railtie's initializer runs (a
    # Permittable::Contract at require time, an eager-loaded controller) and
    # would otherwise never reach it.
    def on_sensitive_parameter(&sink)
      @registry_mutex.synchronize { sensitive_parameter_sinks << sink }
      registry = filter_parameter_registry
      registry.names.each { |name| sink.call(name) } if registry.respond_to?(:names)
      sink
    end

    # The installed sinks. Process-global, like the registry — specs that
    # install one `.clear` this afterwards.
    def sensitive_parameter_sinks
      @sensitive_parameter_sinks ||= []
    end

    # A reusable field list, shareable by any number of contracts — see
    # FieldGroup for the whole story.
    #
    #   AddressFields = Permittable.fields do
    #     required :city, :string
    #     optional :zip,  :string, format: /\A\d{5}\z/
    #   end
    #
    # Splice it into a contract (or another group) with `use`.
    def fields(&)
      FieldGroup.new(&)
    end

    # App-wide default for rules that don't declare their own mode:.
    # :enforce (the default) rejects violating requests; :monitor reports
    # them — same instrumentation event with payload mode: :monitor, plus a
    # logger.warn — and lets the request proceed with the client's values
    # (uncast, declared keys only). This is the rollout switch for brownfield adoption: set it
    # from an initializer (Permittable.mode =
    # ENV.fetch("PERMITTABLE_MODE", "enforce").to_sym) and flip controllers
    # to their final mode one at a time, since a rule's own mode: always
    # wins over this default.
    def mode
      @mode || :enforce
    end

    def mode=(value)
      value = value.to_sym
      raise ArgumentError, "#{LABEL}: mode must be one of #{MODES.join(', ')}" unless MODES.include?(value)

      @mode = value
    end

    # The shape of a rejection: :envelope (the default — the host's
    # #render_error, or the gem's inline JSON) or :problem, which renders RFC
    # 9457 Problem Details as application/problem+json. App-wide, because the
    # error format of an API is a property of the API rather than of any one
    # contract, and set from an initializer:
    #
    #   Permittable.error_format = :problem
    #
    # See ErrorEnvelope, including why :problem opts out of #render_error.
    def error_format
      @error_format || :envelope
    end

    def error_format=(value)
      value = value.to_sym
      raise ArgumentError, "#{LABEL}: error_format must be one of #{ERROR_FORMATS.join(', ')}" unless ERROR_FORMATS.include?(value)

      @error_format = value
    end

    # Base URI for problem `type` members. Unset (the default) leaves the type
    # as RFC 9457's "about:blank"; set it to where the app documents its
    # problem types and each type gets its own URI under it.
    attr_accessor :problem_base_uri

    # Whether the schema-drift guard also checks that a field's declared type
    # matches its column's, on top of checking the column exists.
    #
    # OFF by default, deliberately. Every cross-type declaration has some
    # legitimate use — a :string contract on a date column that lets
    # ActiveRecord do the casting, a :boolean contract on a legacy integer
    # column — and breaking those apps on an upgrade would cost more than the
    # drift it catches. Turn it on and fix what it finds:
    #
    #   Permittable.check_column_types = true
    #
    # It compares type GROUPS rather than exact types, and never fires on a
    # column it has no faithful contract type for. See ColumnGuard.
    def check_column_types
      @check_column_types || false
    end

    def check_column_types=(value)
      raise ArgumentError, "#{LABEL}: check_column_types must be true or false" unless [true, false].include?(value)

      @check_column_types = value
    end

    # Routed actions that `permittable:audit` leaves out of its counts and of
    # `[strict]`, and that `permittable:generate` does not draft for — the
    # endpoints that are not the app's to guard:
    #
    #   Permittable.audit_ignore = %w[active_storage/direct_uploads application#not_found]
    #
    # Each entry is a controller path as Rails routes it (every action of that
    # controller) or "controller#action" (that one action, on every verb — a
    # `via: :all` catch-all is one entry). Ignored actions are still listed,
    # in a section of their own, and an entry that matches no routed action is
    # listed too: an ignore list nothing checks would hide its own typos.
    #
    # Strings only, checked here. A class name is the likeliest mistake and
    # the error names the path meant; a Class is refused because naming one
    # in an initializer autoloads it at boot, which Zeitwerk refuses for a
    # reloadable controller; a Regexp is refused because a pattern would also
    # ignore controllers written AFTER it, and catching a new unguarded
    # endpoint is what the gate is for. Validated as a whole before anything
    # is stored, so a rejected list leaves the previous one in place. nil
    # clears it.
    def audit_ignore
      @audit_ignore || [].freeze
    end

    def audit_ignore=(entries)
      entries = Array(entries).map { |entry| audit_ignore_entry(entry) }
      @audit_ignore = entries.uniq.freeze
    end

    # Whether the audit and the generator also leave out every controller
    # whose source is outside Rails.root — engines and gems: ActiveStorage,
    # ActionMailbox, Rails's own rails/* controllers. On by default, since an
    # app cannot add a contract to a gem's controller; those are listed in
    # the report under their own reason rather than dropped. Turn it off to
    # audit them like the app's own:
    #
    #   Permittable.audit_ignore_outside_root = false
    #
    # See Audit.outside_root? for how a controller is located.
    def audit_ignore_outside_root
      @audit_ignore_outside_root.nil? || @audit_ignore_outside_root
    end

    def audit_ignore_outside_root=(value)
      raise ArgumentError, "#{LABEL}: audit_ignore_outside_root must be true or false" unless [true, false].include?(value)

      @audit_ignore_outside_root = value
    end

    # App-wide fallback copy for a violation code, looked up through I18n
    # under permittable.errors.<code> ("missing", "inclusion", or any Symbol
    # a validate: returned). Consulted only when the field declares no
    # matching `message:` of its own, and only when the host app has I18n —
    # without translations (or without I18n) details keep the bare
    # { param:, code: } shape, so nothing changes for apps that don't opt
    # in. Only a String translation counts; anything else (a nested Hash, a
    # missing-translation object) is ignored rather than leaked to clients.
    #
    # The copy may use `%{param}` (the violation's path, as in `user.email`)
    # and `%{code}`. The translation is read uninterpolated and filled in
    # here, so the client-controlled param is only ever a VALUE, never part
    # of the format string. Only `%{name}` is read, one placeholder at a time:
    # one with no value here (`%{field}`) is left as written beside the ones
    # that have, and `%%` or `%<x>s` stay as the translator wrote them, as
    # they did before there was interpolation. `memo:` is a Hash that keeps the lookup per locale and code
    # for as long as the caller holds it: 200,000 `unknown` violations in one
    # request asked I18n for the same String 200,000 times (34 seconds).
    def default_message_for(code, param: nil, memo: nil)
      default_message_and_param_use(code, param: param, memo: memo).first
    end

    # [message, whether the copy spells `%{param}` itself]. The prose summary
    # names each violation by its param and then its message, so it must not
    # name the param again when the message already does.
    def default_message_and_param_use(code, param: nil, memo: nil)
      return [nil, false] unless defined?(::I18n) && ::I18n.respond_to?(:t)

      key = [::I18n.locale, code.to_s]
      message = memo ? memo.fetch(key) { memo[key] = default_translation(code) } : default_translation(code)
      return [message, false] unless message&.include?("%")

      values = { param: param.to_s, code: code.to_s }
      names_param = false
      text = message.gsub(/%%|%\{(\w+)\}/) do
        name = Regexp.last_match(1)
        next "%%" unless name

        names_param = true if name == "param"
        values.fetch(name.to_sym, Regexp.last_match(0))
      end
      [text, names_param]
    end

    def default_translation(code)
      message = ::I18n.t("permittable.errors.#{code}", default: nil)
      message.is_a?(String) ? message : nil
    end

    private

    # One audit_ignore entry, frozen, or an ArgumentError that says what an
    # entry looks like — and, for a class or a class name, which path it
    # meant: `ActiveStorage::DirectUploadsController` is the path
    # "active_storage/direct_uploads", the same derivation Rails's own
    # controller_path makes.
    def audit_ignore_entry(entry)
      return entry.dup.freeze if entry.is_a?(String) && (AUDIT_IGNORE_ENTRY.match?(entry) || UNAUDITED_KEYS.value?(entry))

      meant = entry.controller_path if entry.is_a?(Class) && entry.respond_to?(:controller_path)
      meant ||= entry.underscore.delete_suffix("_controller") if entry.is_a?(String) && entry.match?(/\A[A-Z]\w*(::[A-Z]\w*)*\z/)
      raise ArgumentError,
            "#{LABEL}: audit_ignore takes controller paths as Rails routes them (\"active_storage/direct_uploads\") " \
            "or \"controller#action\" (\"application#not_found\"), got #{entry.inspect}" \
            "#{" — did you mean #{meant.inspect}?" if meant}"
    end
  end

  # Raised when the request violates the matching contract. `details` is an
  # array of { param:, code: } hashes; `status` is :bad_request for a missing
  # root key, :unprocessable_entity for field violations.
  class InvalidParameters < StandardError
    attr_reader :details, :status

    def initialize(message, details: [], status: :unprocessable_entity)
      super(message)
      @details = details
      @status = status
    end
  end

  # Remembers what `skip_before_action :enforce_params_contract` took out of
  # the callback chain, for Audit. A skip with only:/except:/if:/unless: leaves
  # the callback in the chain behind conditions Rails keeps private, so the
  # only public place to read them is the call itself. Prepended to the
  # controller's singleton class when the gem registers its callback, so it
  # wins whatever the include order of the callbacks module and this one.
  # It calls super with the arguments it was given and returns what super
  # returns; it only looks.
  module SkipRecorder
    ruby2_keywords def skip_before_action(*args, &)
      # A copy: Rails deletes only:/except: from a positional Hash and adds :if to it.
      options = args.last.is_a?(Hash) ? args.last.dup : {}
      return super unless args.any? { |name| name.to_s == "enforce_params_contract" }

      # Rails rebuilds the callback of every class already below this one too,
      # each with its own new object, so each gets the record.
      targets = [self] + descendants
      before = targets.map(&:permittable_hook_callback)
      result = super
      targets.zip(before) { |target, was| target.permittable_record_skip(was, options) }
      result
    end

    def permittable_hook_callback
      _process_action_callbacks.find { |callback| callback.kind == :before && callback.filter == :enforce_params_contract }
    end

    # One state per class, replaced rather than changed, so a subclass's skip
    # never reaches its parent. It holds the callback now in the chain and
    # every skip that produced it: a skip is carried forward from the state
    # only when it was made on that very callback, so a callback declared
    # again afterwards (a new object) starts clean. only:/except: are kept as
    # Rails compares them, action names as Strings.
    def permittable_record_skip(before, options)
      after = permittable_hook_callback
      return if before.nil? || before.equal?(after)

      held = permittable_skips
      skips = held && held[:callback].equal?(before) ? held[:skips] : []
      skip = { only: (Array(options[:only]).to_set(&:to_s) if options[:only]),
               except: (Array(options[:except]).to_set(&:to_s) if options[:except]),
               conditional: options.key?(:if) || options.key?(:unless) }.freeze
      self.permittable_skips = { callback: after, skips: (skips + [skip]).freeze }.freeze
    end
  end

  # The concern's own methods are public (hosts and the RSpec helpers call
  # them), but Rails only treats a method of an abstract ancestor as internal,
  # so they would be routable actions: POST /users/:action named
  # enforce_params_contract answered 204 running no action. Extended only
  # where action_methods exists (not on a plain-Ruby params host). Rails
  # memoizes in @action_methods and clears it in clear_action_methods!, so
  # this reuses that ivar rather than keeping its own.
  module ActionMethods
    def action_methods
      @action_methods ||= super - Permittable.public_instance_methods(false).map!(&:to_s)
    end
  end

  included do
    extend ActionMethods if respond_to?(:action_methods)
    class_attribute :permittable_contracts, instance_accessor: false, default: []
    # The skips of enforce_params_contract SkipRecorder saw (see Audit).
    class_attribute :permittable_skips, instance_accessor: false, default: nil
    # Whether the gem itself ever registered its rescue_from / before_action
    # for this class (a subclass inherits the answer). Asking the callback
    # chain instead would bring back a check the app took out with
    # `skip_before_action :enforce_params_contract`.
    class_attribute :permittable_rescue_registered, :permittable_callback_registered,
                    instance_accessor: false, default: false

    permittable_register_hooks
  end

  # Strict params-shaped coercion, shared by request-time validation and
  # macro-time `default:` checking. Every entry point returns
  # [:ok, cast_value] or [:error, code_string].
  module Coercion
    module_function

    TRUE_VALUES = [true, "true", "1", 1].freeze
    FALSE_VALUES = [false, "false", "0", 0].freeze

    # Pipeline for one scalar field: cast → in / format / length / validate.
    # `normalize:` is NOT applied here — it is its own stage, run by the
    # caller before the absence rule (a value that normalizes to "" is absent
    # like any other empty value), so normalizing again here would call a
    # host's `normalize:` proc twice per value.
    def check_scalar(field, value)
      status, value = cast(field[:type], value)
      return [status, value] unless status == :ok

      check_scalar_rules(field, value)
    end

    # `length:` first, deliberately. It is an O(1) read of a String's size,
    # while `format:` runs a regexp over the whole value and `validate:` runs
    # arbitrary app code — so checking the cheap bound last meant a value the
    # bound already excluded still paid for the expensive ones. A 5 MB string
    # against `length: 1..80` scanned all 5 MB with the field's regexp before
    # being rejected on its length, and an app regexp with poor worst-case
    # behaviour turns that from waste into a lever.
    #
    # The only observable change is which code a value violating BOTH reports:
    # `length` now, rather than `inclusion`/`format`. Reporting the structural
    # failure first is the better answer anyway — a client cannot act on
    # "wrong format" for a value that is also far too long.
    def check_scalar_rules(field, value)
      return [:error, "length"] if field[:length] && !length_ok?(field[:length], value.length)
      return [:error, "inclusion"] if field[:in] && !included_in?(field[:in], value)
      return [:error, "format"] if field[:format] && !format_match?(field[:format], value)

      check_custom(field[:validate], value)
    end

    # A Regexp RAISES rather than answers when a String's encoding cannot meet
    # it — a UTF-8 pattern with non-ASCII characters against UTF-16,
    # Shift_JIS or binary bytes (Encoding::CompatibilityError). A value the
    # pattern cannot even be applied to has not been shown to match, so it is
    # a `format` violation, the answer the client can act on. An app that
    # takes other encodings on purpose (`skip_parameter_encoding`) sees what
    # it saw before this rule, except that the crash is now a 422.
    def format_match?(pattern, value)
      pattern.match?(value)
    rescue EncodingError, ArgumentError
      false
    end

    # Free-form hash. The shape is deliberately undeclared, so the only
    # checks are the bounds the field asked for: breadth (`length:`, the
    # top-level key count, same reading as an array's element count) and
    # nesting (`max_depth:`). The walker (permittable_check_json) runs them
    # before `validate:`, so that it can copy an accepted hash before app
    # code sees it, and an authored `default:`/`example:` goes through that
    # walker too (see AuthoredValues).
    def check_json_bounds(field, value)
      return [:error, "invalid_type"] unless value.is_a?(Hash)
      return [:error, "length"] if field[:length] && !length_ok?(field[:length], value.length)
      return [:error, "depth"] if field[:max_depth] && depth_exceeds?(value, field[:max_depth])

      [:ok, value]
    end

    # Container nesting, with the field's own hash as level 1. An Array counts
    # as a level too — a deeply nested payload is a deeply nested payload
    # whichever container carries it. Bails at the first breach instead of
    # measuring the whole tree.
    def depth_exceeds?(value, limit)
      return false unless value.is_a?(Hash) || value.is_a?(Array)
      return true if limit < 1

      children = value.is_a?(Hash) ? value.each_value : value.each
      children.any? { |child| depth_exceeds?(child, limit - 1) }
    end

    # A custom validator returning a Symbol fails with that symbol as the
    # violation code; false/nil fails as "invalid"; any other truthy value
    # passes.
    def check_custom(validator, value)
      return [:ok, value] unless validator

      verdict = validator.call(value)
      return [:error, verdict.to_s] if verdict.is_a?(Symbol)
      return [:error, "invalid"] unless verdict

      [:ok, value]
    end

    def cast(type, value)
      return cast_file(value) if type == FILE_TYPE
      return [:error, "invalid_type"] unless scalar_shaped?(value)
      return public_send("cast_#{type}", value) unless value.is_a?(String)
      # Bytes that are not valid in the String's OWN encoding are not text in
      # any encoding: every String operation after the cast raises on them
      # (`format:`, the normalize presets, an app's `validate:`). Rails'
      # params builder guards a controller; a standalone Contract#call on a
      # webhook payload has nothing in front of it, so `"caf\xC3"` was a 500.
      return [:error, "invalid_type"] unless value.valid_encoding?

      if type == :string
        # A NUL is no text either: PostgreSQL refuses a string holding U+0000
        # ("string contains null byte"), so keeping it was a 500 at the INSERT.
        # Read as UTF-8, so a UTF-16 String's own zero bytes are not mistaken
        # for one; text with no UTF-8 reading is left to the checks it fails.
        return [:error, "invalid_type"] if utf8_text(value)&.include?("\u0000")

        # A :string is handed back exactly as it arrived, in its own encoding.
        # `skip_parameter_encoding` / `param_encoding` send a controller binary
        # or Shift_JIS text ON PURPOSE, and converting it would hand the app
        # something other than what it asked Rails for.
        return cast_string(value)
      end

      # A UTF-8 String IS already its own inspection copy — the check just
      # above already scanned it — so utf8_text would only scan the same
      # object a second time for no new answer. Every other encoding still
      # goes through it: a US-ASCII or binary String is a NEW object once
      # force_encoding'd, and one only `encode` could produce is not yet
      # known to be valid UTF-8 at all.
      text = value.encoding == Encoding::UTF_8 ? value : utf8_text(value)
      text ? public_send("cast_#{type}", text) : [:error, "invalid_type"]
    end

    # Encodings whose bytes are READ as UTF-8 rather than converted: UTF-8
    # itself, US-ASCII (a subset of it), and binary — which names no
    # encoding at all, and is how a raw socket read or an unlabelled file
    # hands a payload over.
    UTF8_READABLE = [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].freeze

    # A UTF-8 copy of a String, for INSPECTION only — the text a number, a
    # boolean or a date is parsed from — or nil when there is no UTF-8
    # reading of it. The value handed back to the app is never this copy.
    #
    # Parsing the String itself went wrong for any encoding but UTF-8:
    # `Integer()` on UTF-16 "12" raised Encoding::CompatibilityError, and
    # `BigDecimal` read the same String byte by byte and returned 1 — a wrong
    # answer where the other at least crashed.
    #
    # Binary and US-ASCII are read as UTF-8 (on a copy — the caller's String
    # keeps its encoding), anything else is converted with `encode`, and a
    # result that is not valid UTF-8, or a conversion that raises, is nil.
    def utf8_text(value)
      text = if value.encoding == Encoding::UTF_8 then value
             elsif UTF8_READABLE.include?(value.encoding) then value.dup.force_encoding(Encoding::UTF_8)
             else value.encode(Encoding::UTF_8)
             end
      text.valid_encoding? ? text : nil
    rescue EncodingError
      nil
    end

    # utf8_text for text the gem must REPORT rather than judge — a client's
    # undeclared key, written into a violation's `param`, the exception
    # message and the log line. Refusing is not an option there, so what
    # cannot be read is replaced with U+FFFD. Otherwise the undeclared key
    # "caf\xC3" was copied raw into the 422 and rendering it raised
    # JSON::GeneratorError, and a UTF-16 key raised
    # Encoding::CompatibilityError while its path was being interpolated.
    # Only undeclared keys come here (see permittable_unknown_key_violation):
    # a declared key is the contract's own UTF-8 name.
    def reportable_text(value)
      utf8_text(value) || scrubbed_text(value)
    end

    def scrubbed_text(value)
      return value.dup.force_encoding(Encoding::UTF_8).scrub if UTF8_READABLE.include?(value.encoding)

      value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    rescue EncodingError
      value.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # Exactly the upload objects ActionController::Parameters permits as
    # scalars (its PERMITTED_SCALAR_TYPES): what Rails' multipart parser
    # builds, and what rack-test sends. Each constant is looked up at call
    # time, so the gem loads and a standalone Contract works without
    # ActionDispatch or rack-test. The object is handed back as it came.
    def cast_file(value)
      upload = (defined?(ActionDispatch::Http::UploadedFile) && value.is_a?(ActionDispatch::Http::UploadedFile)) ||
               (defined?(Rack::Test::UploadedFile) && value.is_a?(Rack::Test::UploadedFile))
      upload ? [:ok, value] : [:error, "invalid_type"]
    end

    # Arrays, hashes, and nested ActionController::Parameters
    # (`?age[]=1`, `?age[x]=1`) can never satisfy a scalar type.
    def scalar_shaped?(value)
      return false if value.is_a?(Array) || value.is_a?(Hash)
      return false if defined?(ActionController::Parameters) && value.is_a?(ActionController::Parameters)

      true
    end

    # A String is returned as given. The request walker has already copied
    # it on the way in (Permittable#permittable_normalized), before
    # `normalize:` could see it — copying here as well would allocate twice
    # per value and still come too late for a mutating `normalize:` proc.
    def cast_string(value)
      case value
      when String then [:ok, value]
      # BigDecimal#to_s defaults to engineering notation ("0.15e1" for 1.5) —
      # stdlib's own rendering, only ever masked in a host that has loaded
      # Rails' active_support/core_ext/big_decimal/conversions, which patches
      # the default format to "F". A :decimal default:/example: cast through
      # here (a plain :string field, not :decimal itself) must render the same
      # way regardless of whether that patch happens to be loaded.
      when BigDecimal then [:ok, value.to_s("F")]
      when Numeric then foreign_numeric { [:ok, value.to_s] }
      when true, false then [:ok, value.to_s]
      else [:error, "invalid_type"]
      end
    end

    # Kernel#Integer/Float and BigDecimal() all accept underscore digit
    # separators and surrounding whitespace — a convenience for a NUMBER
    # LITERAL IN RUBY SOURCE, not for a request body. "1_8" is not how a
    # client spells eighteen, and " 99 " is not how one spells ninety-nine;
    # silently accepting either is the same kind of leniency as the
    # NaN/Infinity/`0e10` cases below, just arriving from a different door.
    # Checked against the raw String before any of those delegate, so a
    # non-canonical spelling never reaches them at all.
    INTEGER_FORMAT = /\A[+-]?\d+\z/
    NUMERIC_FORMAT = /\A[+-]?(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?\z/

    def cast_integer(value)
      case value
      when Integer then [:ok, value]
      # NaN and Infinity first: `truncate` raises FloatDomainError on them (a
      # RangeError, which the ArgumentError rescue below does not catch), and
      # no integer is what either one sent. Same rule as finite_float.
      when Float then value.finite? && value == value.truncate ? [:ok, value.to_i] : [:error, "invalid_type"]
      when String then value.match?(INTEGER_FORMAT) ? [:ok, Integer(value, 10)] : [:error, "invalid_type"]
      else [:error, "invalid_type"]
      end
    rescue ArgumentError
      [:error, "invalid_type"]
    end

    def cast_float(value)
      case value
      # A Complex is not real? (a real number), so never a Float — even Complex(1, 0),
      # which :integer and :decimal refuse too ("1+0i" is no spelling of either).
      # Taking the ones whose to_f happens to work would make the rule "the
      # imaginary part is an exact zero": Complex(1, 0.0).to_f raises RangeError
      # just as Complex(1, 1) does, and a contract must not raise on input.
      #
      # A zero Numeric is a genuine zero; one that only BECAME zero in to_f
      # (BigDecimal("1e-400"), Rational(1, 10**400)) is underflow, exactly as
      # for the String of it, so a nonzero one passes its text for the check.
      when Numeric
        foreign_numeric do
          value.real? ? finite_float(value.to_f, source: (value.to_s unless value.zero?)) : [:error, "invalid_type"]
        end
      when String then value.match?(NUMERIC_FORMAT) ? finite_float(Float(value), source: value) : [:error, "invalid_type"]
      else [:error, "invalid_type"]
      end
    rescue ArgumentError
      [:error, "invalid_type"]
    end

    # The Numeric branches call to_f, to_s and zero? on a value whose class
    # the caller chose: Complex(1, 1).to_f raises RangeError, and a custom
    # Numeric may raise anything. A value that cannot be converted is not a
    # value of the type, so it is an invalid_type violation rather than an
    # exception out of #call (a 500 where a 422 is due). Wrapped around the
    # Numeric branches only; the other branches call nothing a caller wrote.
    def foreign_numeric
      yield
    rescue StandardError
      [:error, "invalid_type"]
    end

    # A Float that is not finite does not represent what was sent. "1e400"
    # overflows to Infinity and "1e-400" underflows to zero — both silently,
    # and both leaving a value no column can faithfully store.
    #
    # Underflow is only visible against the source text, since the result is
    # an ordinary 0.0: a zero result is rejected when the string it came from
    # named a nonzero SIGNIFICAND. Only the significand, because "0e10" is a
    # genuine zero whose exponent digits say nothing about the value — as are
    # "0", "0.0" and "0.0000". A Numeric is checked the same way, by its to_s
    # (see cast_float).
    def finite_float(result, source: nil)
      return [:error, "invalid_type"] unless result.finite?
      return [:error, "invalid_type"] if result.zero? && nonzero_significand?(source)

      [:ok, result]
    end

    def nonzero_significand?(source)
      return false unless source

      source.split(/[eE]/, 2).first.match?(/[1-9]/)
    end

    # Rational#to_s is "1/2", which BigDecimal() cannot read, so the generic
    # Numeric branch refused every Rational, even a whole one (3r).
    def cast_decimal(value)
      case value
      when Rational then rational_to_decimal(value)
      when Numeric then foreign_numeric { finite_decimal(BigDecimal(value.to_s)) }
      when String then value.match?(NUMERIC_FORMAT) ? finite_decimal(BigDecimal(value), source: value) : [:error, "invalid_type"]
      else [:error, "invalid_type"]
      end
    rescue ArgumentError
      [:error, "invalid_type"]
    end

    # A Rational is exactly a decimal only when its reduced denominator has
    # no prime factor but 2 and 5 (1/2, 3/40), and then it divides 10**k for
    # k = its bit length, which is at least the exponent of either factor.
    # Anything else (1/3) has no finite expansion, so a BigDecimal could hold
    # it only rounded at a precision this gem would have to pick. That is the
    # guess every other coercion here refuses, so it is invalid_type.
    def rational_to_decimal(value)
      denominator = value.denominator
      scale = denominator.bit_length
      return [:error, "invalid_type"] unless ((10**scale) % denominator).zero?

      finite_decimal(BigDecimal("#{value.numerator * (10**scale) / denominator}e-#{scale}"))
    end

    # BigDecimal("NaN") and BigDecimal("Infinity") SUCCEED where Float()
    # raises, so a client could send the literal string "NaN" for a price and
    # have it stored. Nothing else in the gem disagreed with itself this
    # loudly: :float rejected those strings and :decimal did not.
    #
    # BigDecimal's exponent is far wider than a Float's, but it is bounded:
    # "1e99999999999999999999" overflows to Infinity, refused above, and
    # "1e-99999999999999999999" underflows to zero — silently, like a Float,
    # so the same nonzero-significand rule as finite_float applies.
    def finite_decimal(result, source: nil)
      return [:error, "invalid_type"] unless result.finite?
      return [:error, "invalid_type"] if result.zero? && nonzero_significand?(source)
      return [:error, "invalid_type"] if source && amplified?(result, source)

      [:ok, result]
    end

    # How many digits a :decimal's plain form may run to beyond what the
    # client actually sent. See amplified?.
    DECIMAL_DIGIT_ALLOWANCE = 1_000

    # BigDecimal keeps a huge exponent exactly: "1e4000000000000000000" is 22
    # bytes and a finite value. But a database adapter quoting it, JSON
    # rendering, BigDecimal#to_s and a log line all build its plain form,
    # which is NoMemoryError there — and with a smaller exponent
    # ("1e1000000000"), a gigabyte string from a dozen bytes of request.
    # So a String whose plain form would run past both a thousand digits and
    # its own length is refused: "1e400" and "1e-999" still cast, and so
    # does any number spelled out digit by digit, however long, since the
    # request already paid for every digit.
    def amplified?(result, source)
      result.exponent.abs > [DECIMAL_DIGIT_ALLOWANCE, source.length].max
    end

    # eql?, not ==: 1.0, BigDecimal("1"), Rational(1, 1) and Complex(1, 0) are
    # == 1, and a JSON `1.0` arrives as a Float, but only the Integer is listed.
    def cast_boolean(value)
      return [:ok, true] if TRUE_VALUES.any? { |true_value| true_value.eql?(value) }
      return [:ok, false] if FALSE_VALUES.any? { |false_value| false_value.eql?(value) }

      [:error, "invalid_type"]
    end

    # Date.parse fills in what a string omits FROM TODAY: "09/2026" becomes
    # the 1st, "5th" becomes this month of this year. That is a guess, and a
    # non-deterministic one — the same request means different things on
    # different days — which is exactly what this coercion exists to refuse.
    # So the string must name all three parts; which format it names them in
    # is Date.parse's business, and every complete format it understands
    # ("2026-09-05", "2026/09/05", "Sep 5, 2026") still works.
    def cast_date(value)
      case value
      # Ahead of Date, which DateTime subclasses: `when Date` handed a
      # DateTime back whole, time of day included, so `default:
      # DateTime.new(2026, 1, 5, 12)` was stored as noon and exported as a
      # date-time under `format: date` — while a Time was refused outright,
      # and an in: member was read as an instant. Every instant is now read
      # the way that member is (see date_of_instant).
      when Time, DateTime
        date = date_of_instant(value)
        date ? [:ok, date] : [:error, "invalid_type"]
      when Date then [:ok, value]
      when String
        value = value.delete_prefix(BOM) if value.start_with?(BOM)
        # A bare ISO date ("2026-09-05", the common case) carries no zone, T
        # or offset, so it skips every check for one.
        plain = PLAIN_ISO_DATE.match?(value)
        return cast_date_instant(value) if !plain && (ISO_DATE_AT_OFFSET.match?(value) || ISO_DATE_T.match?(value))

        found = Date._parse(value)
        return [:error, "invalid_type"] unless complete_date?(found)
        return cast_date_instant(value, found) if names_an_instant?(found)

        # No time found, but a zone or offset may have been dropped
        # ("5/9/2026 -0500", "2026-09-05 EST") or an hour with it
        # ("2026-09-05T10"), which :datetime refuses or reads the same way.
        if !plain && (dropped = dropped_tail(value, found))
          return date_at_midnight(*dropped)
        end
        return [:error, "invalid_type"] if !plain && unread_text?(value, found)

        # Built from the components rather than re-running Date.parse, which
        # would parse the same string a second time — and Date.parse is the
        # expensive half. Date.new applies the same calendar validation, so
        # "2026-02-30" still fails.
        [:ok, Date.new(found[:year], found[:mon], found[:mday])]
      else [:error, "invalid_type"]
      end
    rescue ArgumentError, RangeError
      [:error, "invalid_type"]
    end

    # Date._parse is the layer under Date.parse, and reports which components
    # it actually FOUND rather than the filled-in result.
    def complete_date?(found)
      found.key?(:year) && found.key?(:mon) && found.key?(:mday)
    end

    # A time of day or a zone, as opposed to a bare calendar date.
    def names_an_instant?(found)
      %i[hour min sec sec_fraction zone offset].any? { |part| found.key?(part) }
    end

    # A String that carries a time or a zone is the instant it names, read
    # exactly as :datetime reads it (a zoneless one as UTC, an impossible
    # time or an offset Ruby cannot honour refused) and then as a Time is
    # read: a date only at midnight UTC. Keeping just the calendar day
    # accepted "T25:00:00Z" and "+24:00", and turned "T23:30:00-05:00",
    # which is the next day in UTC, into the day before.
    #
    # The Date is built from the components, like a date-only String's,
    # because Time#to_date reads the proleptic Gregorian day in the Julian
    # calendar before 1582 ("1500-01-01T00:00:00Z" became 1499-12-23).
    #
    # `found` is the String's Date._parse, when the caller has it and has
    # ruled out the ISO forms cast_datetime reads without one; :datetime's
    # reading of it is then the same, with one parse fewer.
    def cast_date_instant(value, found = nil)
      date_at_midnight(*(found ? cast_parsed_datetime(value, found) : cast_datetime(value)))
    end

    # The Date of an instant read from a String when it is midnight UTC.
    def date_at_midnight(status, instant)
      date = date_of_instant(instant) if status == :ok
      date ? [:ok, date] : [:error, "invalid_type"]
    end

    # The date a Time or DateTime IS, or nil: its UTC date when it is
    # exactly midnight UTC. That is the instant ActiveSupport compares a
    # Date as, and the one :datetime reads a Date as, so the two types map
    # onto each other and back. Any other instant has a time of day, which
    # a Date cannot hold, so it is not a date at all — the answer a Time
    # with a time of day always got. Shared by cast_date and
    # instant_as_date, so a value and an in: member cannot be read
    # differently; and always a plain Date, never the DateTime it came as.
    #
    # Built from the UTC components, as a String is (cast_date), not with
    # Time#to_date: that keeps the instant's day NUMBER and labels it in the
    # Julian calendar before the 1582 reform, so Time.utc(1500, 1, 1) came
    # out as 1499-12-23 while "1500-01-01" was 1500-01-01.
    #
    # A day the 1582 reform skipped (1582-10-05..14) is no Date, as the String
    # "1582-10-10" is none, so it is nil here and every caller gives its usual
    # error. :datetime is proleptic Gregorian and does accept those days; the
    # two differ there by design, :date being the String path's calendar.
    #
    # A DateTime is read by its own civil day, not through #to_time: stdlib's
    # converts by day number, so outside Rails (ActiveSupport converts by
    # component) a DateTime before 1582 landed 9 days late.
    def date_of_instant(instant)
      if instant.is_a?(DateTime)
        utc = instant.new_offset(0)
        return unless utc.hour.zero? && utc.minute.zero? && utc.second.zero? && utc.sec_fraction.zero?
      else
        utc = instant.to_time.getutc
        return unless utc == utc.beginning_of_day
      end
      return unless Date.valid_date?(utc.year, utc.month, utc.day)

      Date.new(utc.year, utc.month, utc.day)
    end

    # A zoneless String parses as UTC regardless of the host timezone
    # (deterministic); explicit offsets are honoured and normalised to UTC.
    def cast_datetime(value)
      case value
      # DateTime is listed here, ahead of Date, because it subclasses Date.
      # `getutc` rather than `utc`: `Time#utc` converts the RECEIVER, and
      # `Time#to_time` returns self, so `value.to_time.utc` silently rewrote
      # the caller's own object. A TimeWithZone's `getutc` hands back the
      # instance it caches internally, so that one is duped.
      when ActiveSupport::TimeWithZone then [:ok, value.getutc.dup]
      when Time, DateTime then [:ok, value.to_time.getutc]
      when Date then [:ok, Time.utc(value.year, value.month, value.day)]
      when String
        value = value.delete_prefix(BOM) if value.start_with?(BOM)
        # Same rule as :date — the DATE part must be named in full, or it is
        # taken from today ("10:30" meant today at 10:30). An absent TIME part
        # is fine and means midnight, which is the documented reading of a
        # date given to a :datetime field.
        #
        # Unlike :date this still parses twice, deliberately: rebuilding a
        # Time from components would have to reimplement DateTime.parse's
        # handling of offsets, zone names and sub-second precision, and
        # getting that subtly wrong costs more than the parse.
        #
        # Parsed in the proleptic Gregorian calendar, which is what ISO 8601
        # and Time use. DateTime.parse defaults to the 1582 Italian reform
        # and read an earlier date as Julian; stdlib's DateTime#to_time then
        # converts by day number, so "1500-01-01" became 1500-01-10 — unless
        # the host had loaded ActiveSupport's DateTime#to_time, which
        # converts by component. Gregorian, both agree.
        if (iso = ISO_DATE_AT_OFFSET.match(value)) then return midnight_at_offset(*iso.captures)
        elsif ISO_DATE_T.match?(value) then return [:error, "invalid_type"]
        end

        cast_parsed_datetime(value, Date._parse(value))
      else [:error, "invalid_type"]
      end
    rescue ArgumentError, RangeError
      [:error, "invalid_type"]
    end

    # cast_datetime's reading of a String once Date._parse has `found` its
    # parts, shared with cast_date_instant so a :date need not parse twice.
    def cast_parsed_datetime(value, found)
      return [:error, "invalid_type"] unless complete_date?(found) && honoured_zone?(found)

      dropped = dropped_tail(value, found)
      return dropped if dropped
      return [:error, "invalid_type"] if unread_text?(value, found)

      [:ok, DateTime.parse(value, true, Date::GREGORIAN).to_time.utc]
    rescue ArgumentError, RangeError
      [:error, "invalid_type"]
    end

    # A zone the parser could not turn into an offset — an offset of a day
    # or more ("+24:00", "-99:00", "+99") or an abbreviation it does not
    # know ("XYZ") — is reported as a zone with no offset, or with one
    # beyond a day, and DateTime.parse then reads the wall clock as UTC: an
    # instant hours away from the one the client named. The client stated a
    # zone, so it is refused rather than guessed at.
    def honoured_zone?(found)
      return true unless found.key?(:zone)

      offset = found[:offset]
      !offset.nil? && offset.abs < 86_400
    end

    # An ISO date followed by an offset or Z and no time of day
    # ("2026-09-05-05:00", "2026-09-05 +05:00", "20260905Z"): XSD xs:date and
    # Java's ISO_DATE, for midnight at that offset. Date._parse does not read
    # it so — it takes "-05:00" for the TIME 05:00 and drops the sign, or
    # drops "-0500" altogether — so the instant is built from the captures.
    # Only the whole String counts, so a plain "2026-09-05" (which ends in
    # "-05") never matches, and costs nothing more than the match.
    ISO_DATE_AT_OFFSET = /\A\s*(\d{4})(-?)(\d{2})\2(\d{2})\s*(Z|z|[+-]\d{2}(?::?\d{2})?)\s*\z/

    # An ISO date followed by a "T" and no time ("2026-09-05T",
    # "20260905T-0500"). Ruby reads a lone letter as a military zone, T as
    # -07:00, or drops it with whatever follows, so it is refused rather
    # than read as some instant the client did not write.
    ISO_DATE_T = /\A\s*\d{4}(-?)\d{2}\1\d{2}[Tt](?!\s*\d)/

    # An ISO date and nothing else, which none of the above can match.
    PLAIN_ISO_DATE = /\A\s*\d{4}-?\d{2}-?\d{2}\s*\z/

    # A signed number at the end of a String, and whether a space sets it
    # apart from what comes before ("5/9/2026 -0500" but not "2026-09-05").
    SIGNED_TAIL = /(\s)?[+-]\d+(?::\d+)*\s*\z/
    private_constant :ISO_DATE_AT_OFFSET, :ISO_DATE_T, :PLAIN_ISO_DATE, :SIGNED_TAIL

    # The captures of ISO_DATE_AT_OFFSET as the instant they name, held to
    # the rule any other offset is (honoured_zone?): "+24:00" and "-99:00"
    # are refused, and so are minutes past 59 ("+05:99"), which the parser
    # reports with no offset. Date.new checks the day ("2026-02-30Z"), which
    # Time.utc would roll over into March.
    def midnight_at_offset(year, _dash, mon, mday, zone)
      year, mon, mday = [year, mon, mday].map { |part| Integer(part, 10) }
      offset = zone_offset(zone)
      return [:error, "invalid_type"] unless honoured_zone?(zone: zone, offset: offset)

      Date.new(year, mon, mday, Date::GREGORIAN)
      [:ok, Time.utc(year, mon, mday) - offset]
    end

    # "Z", "+05", "-0530" or "+05:30" in seconds east of UTC, or nil when
    # the minutes are not minutes.
    def zone_offset(zone)
      return 0 if zone.casecmp?("z")

      hours = Integer(zone[1, 2], 10)
      minutes = Integer(zone[3..].delete(":").rjust(1, "0"), 10)
      return if minutes > 59

      (zone.start_with?("-") ? -1 : 1) * ((hours * 3600) + (minutes * 60))
    end

    # An ISO date, then a "T": what follows is an ISO time, so a parse that
    # found no hour ("2026-09-05T10", "T1030", "T10Z") dropped it.
    ISO_DATE_T_START = /\A\s*\d{4}(-?)\d{2}\1\d{2}[Tt]/

    # Trailing words, set apart by a space: a zone name ("EST", "Eastern
    # Standard Time", "W. Europe Standard Time") or a day or era word. The
    # first word may be one letter, which is a military zone or the ISO "T"
    # and so no zone here, but still stands where an hour was lost.
    ZONE_NAME_TAIL = /(?<=\s)[[:alpha:]](?:\.|[[:alpha:]]+)?[[:alpha:].]*(?:\s+[[:alpha:].]+)*\z/

    # An era word at the start of such a tail: the parser reads it with the
    # date ("Sep 5 2026 BC" is the year -2025), so it is not what follows.
    ERA_WORD = /\A(?:a\.?\s?d\.?|c\.?\s?e\.?|b\.?\s?c\.?(?:\s?e\.?)?)(?:\s+|\z)/i

    # What ends a date the way git, `date` and Time#to_s write it, with the
    # offset after the year: "Sat Sep 5 10:00:00 2026", "Sep 5 10:00 2026".
    TIME_THEN_YEAR = /\d:\d{2}(?::\d{2}(?:[.,]\d+)?)?\s+\d{4}\s*\z/
    private_constant :ZONE_NAME_TAIL, :ERA_WORD, :TIME_THEN_YEAR

    # What Date._parse did with the END of a date or date-time String when it
    # dropped or misplaced it, as nil when it did neither, or the result
    # ([:ok, instant] or [:error, "invalid_type"]) the String must be given:
    #
    # - an hour after an ISO "T" it did not find ("2026-09-05T10");
    # - a trailing offset taken for a time of day ("Sep 5 2026 -05:00",
    #   "2026-09-05 10 -05:00", "2026-09-05 UTC-05:00") or dropped without a
    #   trace ("5/9/2026 -0500", "12:00 2026-09-05 -05:00"), outside the ISO
    #   form midnight_at_offset reads. An offset after "10:00:00 2026" is the
    #   exception: that is git's and ctime's format, which puts it after the
    #   year, so it is read, like a zone name;
    # - a trailing zone NAME, which it reads only next to a time of day:
    #   "2026-09-05 EST" is midnight at -05:00 and "Sat Sep 5 10:00:00 2026
    #   EST" 10:00 there. A name it does not know is refused like any other
    #   zone (honoured_zone?), and so is ANY other word after a complete date
    #   ("2026-09-05 noon"), since all it can be is a zone. A day name and an
    #   era word are what the parser reads as part of the date, not a zone.
    #
    # The tail is the culprit when the parser found no zone and the String
    # without it names the same date (and time). Only a String that ends in a
    # signed number or a word is parsed again, so a plain "2026-09-05" is not.
    def dropped_tail(value, found)
      # "at" joins a date to its time, and Ruby reads it as a zone (or drops it) when none follows.
      return [:error, "invalid_type"] if /\sat\s*\z/i.match?(value)
      return [:error, "invalid_type"] if !found.key?(:hour) && ISO_DATE_T_START.match?(value)
      return if found.key?(:zone)

      if (tail = SIGNED_TAIL.match(value))
        # An offset glued to a zone name with no time ("2026-09-05 GMT+5") is
        # read below as midnight at that offset; one glued to a date is a
        # part of it ("2026-09-05" ends in "-05").
        named = !tail[1] && !found.key?(:hour) && /\s[[:alpha:]]+\z/.match(tail.pre_match)
        return unless tail[1] || found.key?(:hour) || named

        rest = Date._parse(tail.pre_match)
        return unless same_date?(rest, found)
        return glued_zone(named, tail[0].strip, found) if named

        git_style = tail[1] && found.key?(:hour) && TIME_THEN_YEAR.match?(tail.pre_match) && same_time?(rest, found)
        git_style ? instant_in_zone(tail.pre_match, tail[0].strip) : [:error, "invalid_type"]
      elsif (tail = ZONE_NAME_TAIL.match(value))
        pre = tail.pre_match
        text = tail[0]
        if (era = ERA_WORD.match(text))
          pre += era[0]
          text = era.post_match
        end
        # The era is part of the date, so the hour a lost one hid is looked
        # for before it ("2026-09-05 10 A.D.", "2026-09-05 10 AD EST").
        head = era ? Date._parse(tail.pre_match) : nil
        return same_time?(head, found) ? nil : [:error, "invalid_type"] if text.empty?

        rest = Date._parse(pre)
        return unless same_date?(rest, found)

        zone = Date._parse("00:00 #{text}")
        return unless zone.key?(:zone) # a day name
        # The hour the tail made the parser lose ("2026-09-05 10 EST").
        return [:error, "invalid_type"] unless same_time?(head || rest, found)
        # A single letter is a military zone, which is no zone here: alone it
        # is nothing ("2026-09-05 a", "A."), but the rest of an initial-led
        # name Ruby did not know ("W. Europe") is dropped, so it is refused
        # like any other word it does not know.
        return text.match?(/\A[[:alpha:]]\.?\z/) ? nil : [:error, "invalid_type"] if zone[:zone].length == 1

        instant_in_zone(pre, text)
      end
    end

    # A signed offset after a zone name ("GMT+5", "UTC+0530") is that zone to
    # Ruby when it reads it next to a time, so the String is midnight at it.
    # A name it does not read whole ("EST+5") or honour ("UTC+99") is refused.
    # What comes before the zone is held to the rules of any date String: no
    # hour a lost tail hid ("2026-09-05 10 AD GMT+5"), no second zone, and the
    # offset is hours ("+5", "+05") or hhmm with minutes a minute ("+0530").
    def glued_zone(word, offset, found)
      zone = "#{word[0].strip}#{offset}"
      pre = Date._parse(word.pre_match)
      return [:error, "invalid_type"] unless offset.match?(GLUED_OFFSET) && Date._parse("00:00 #{zone}")[:zone] == zone
      return [:error, "invalid_type"] unless same_time?(pre, found) && !pre.key?(:zone) && dropped_tail(word.pre_match, pre).nil?

      instant_in_zone(word.pre_match, zone)
    end

    # The wall clock `date` names, as it is read in the zone `text` names:
    # [:ok, instant], or an error when Ruby cannot honour the zone.
    def instant_in_zone(date, text)
      zone = Date._parse("00:00 #{text}")
      return [:error, "invalid_type"] unless zone.key?(:zone) && honoured_zone?(zone)
      # Ruby reads a zone name and drops what follows it ("EST xyz" is EST).
      return [:error, "invalid_type"] unless zone[:zone].casecmp?(text.split.join(" "))
      return [:error, "invalid_type"] if unread_text?(date, Date._parse(date))

      [:ok, DateTime.parse(date, true, Date::GREGORIAN).to_time.utc - zone[:offset]]
    end

    # Text Date._parse read nothing from, which the parse then leaves out of
    # the result without a word: "2026-01-01xyz", a second date after the
    # first ("2026-01-15\n2099-12-31"), "<script>", and any control or
    # zero-width character (the parser takes it for a space). Found by
    # leaving each word and number out in turn: if the parse is unchanged,
    # that part of the String meant nothing to it.
    #
    # A part may stay unread only when it says nothing new: the T of an ISO
    # date-time, an ordinal or era word, "at", a lone letter after a date, an am
    # or pm the hour already says, or an offset or zone name that repeats the
    # one read ("EDT -04:00", "+0000 UTC"; "-0400 PST" disagrees, so is
    # refused). Remarks are set aside: a bracketed name ("(Central Daylight
    # Time)", "(heure d'été de l'Est)"), an RFC 9557 zone id
    # ("[Europe/London]", "[u-ca=japanese]": the offset governs) and Go's "m=+0.1".
    def unread_text?(value, found)
      return false if ISO_DATE_TIME.match?(value) || PLAIN_ISO_DATE.match?(value) # all of it is read; skips the parses below
      return true if value.match?(INVISIBLE)

      text = value.gsub(REMARK, " ")
      # A remark the parser read (a "(Sat)") is part of the parse: look at it too.
      text = value if text != value && Date._parse(text) != found
      # "(GMT+02:00)" after "GMT+0200": a remark that repeats the offset read.
      text = text.gsub(OFFSET_REMARK) do
        Date._parse("00:00 GMT#{Regexp.last_match(1)}")[:offset] == found[:offset] ? " " : Regexp.last_match(0)
      end
      text = text.gsub(%r{[^-+',./:@[:alnum:]\[\]]+}, " ")
      return true if text.scan(PART).size > MAX_PARTS # each part below costs a parse

      text.scan(PART) do
        part = Regexp.last_match
        next if part[0].match?(part.pre_match.match?(/\d\z/) ? GLUED_NOISE : LONE_WORD)
        next if part[0].casecmp?("at") && found.key?(:hour) && part.post_match.match?(/\d/) # joins a date to its time
        # "10:30 am", "12 pm" and "22:00 pm" are what the hour already says.
        next if { "am" => found[:hour].to_i < 12, "pm" => found[:hour].to_i >= 12 }[part[0].downcase]
        next unless Date._parse("#{part.pre_match} #{part.post_match}") == found # the parse needed this part

        # What it left unread may still repeat the zone read, or label it.
        zone = Date._parse("00:00 #{part[0]}")[:offset] if found[:offset]
        next if zone && (zone == found[:offset] || offset_label?(found, part))

        return true
      end
      false
    end

    # "+0800 CST": a zone abbreviation right after the numeric offset read is a
    # label for it (Go and `date` print one), even where Ruby's table maps it to
    # another offset. The other order ("CST +08:00") reads the abbreviation, so no.
    def offset_label?(found, part)
      found[:zone].match?(/\A[+-]/) && part[0].match?(/\A[[:alpha:]]+\z/) && part.pre_match.rstrip.end_with?(found[:zone])
    end

    def same_time?(rest, found)
      TIME_PARTS.all? { |part| rest[part] == found[part] }
    end

    TIME_PARTS = %i[hour min sec sec_fraction].freeze
    GLUED_OFFSET = /\A[+-](?:\d{1,2}|\d{2}[0-5]\d)\z/
    ISO_DATE_TIME = /\A\d{4}-?\d\d-?\d\d[Tt ]\d\d:?\d\d(?::?\d\d(?:[.,]\d+)?)?(?:[Zz]| ?[+-]\d\d(?::?\d\d)?)?\z/
    # One leading U+FEFF is a UTF-8 signature (a CSV or text file saved with one), not text.
    BOM = "\uFEFF".freeze
    INVISIBLE = /[\p{Cc}\p{Cf}&&[^\s]]/
    REMARK_TEXT = /[\p{L}\p{M} .'’,&-]/
    REMARK = %r{\((?:#{REMARK_TEXT}|\(#{REMARK_TEXT}*\))*\)|(?:\[!?[\w/+=:-]+\])+\z|\sm=[+-]\d+(?:\.\d+)?\z}
    # No date format in use has more parts than this: the longest read in the
    # specs and corpora has 8, e.g. "September 5, 2026 at 10:00:00 AM GMT+2".
    MAX_PARTS = 16
    PART = /[[:alpha:]]+|[+-]?\d[^[:alpha:]\s]*/
    GLUED_NOISE = /\A(?:t|st|nd|rd|th)\z/i
    # No /i: Onigmo then lets [[:alpha:]] match a ligature's folding ("st", "ss", "ff") once it has met non-ASCII text.
    LONE_WORD = /\A(?:[[:alpha:]]|[Aa][Dd]|[Cc][Ee])\z/
    OFFSET_REMARK = /\((?:GMT|UTC)([+-]\d{1,2}(?::?\d{2})?)\)/
    private_constant :TIME_PARTS, :GLUED_OFFSET, :ISO_DATE_TIME, :BOM, :INVISIBLE, :REMARK_TEXT, :REMARK, :MAX_PARTS, :PART,
                     :GLUED_NOISE, :LONE_WORD, :OFFSET_REMARK

    def same_date?(rest, found)
      complete_date?(rest) && rest.values_at(:year, :mon, :mday) == found.values_at(:year, :mon, :mday)
    end

    # Presets only make sense on String input; a non-String value (JSON
    # numbers, booleans) skips normalization and goes straight to the cast.
    #
    # A String that is not valid in its own encoding is left as it came, for
    # the cast to refuse: every preset raises on invalid bytes, and an app's
    # own proc would be handed input it never agreed to see. It is not empty,
    # so the absence rule in between cannot mistake it for a missing value.
    #
    # A VALID String in another encoding is normalized in that encoding —
    # `:strip` works on binary and Shift_JIS alike — and when a BUILT-IN
    # PRESET cannot handle the encoding (`:squish` on UTF-16 raises
    # Encoding::CompatibilityError) the value is left as it is rather than
    # raising.
    #
    # That leniency is only for the gem's own presets, identified by object
    # identity against NORMALIZERS' values (resolve_normalizer! replaces
    # field[:normalize] with the exact Proc from that Hash, so a preset and
    # an app-supplied Proc are never the same object). An app's own Proc
    # raising is never swallowed, on ANY encoding: `normalize: ->(v) { raise
    # ArgumentError, "..." if ... }` is a business rule, not an encoding
    # failure, and treating its raise as "this encoding defeated the
    # normalizer" would have let exactly the input a UTF-8 request could not
    # bypass the very check it names.
    def apply_normalize(normalizer, value)
      return value unless normalizer && value.is_a?(String)
      return value unless value.valid_encoding?
      return normalizer.call(value) unless NORMALIZERS.value?(normalizer)

      begin
        normalizer.call(value)
      rescue EncodingError, ArgumentError
        value
      end
    end

    # nil and "" are both ABSENT — see the module comment. The VALUE half of
    # that rule (the walker adds the key-presence half), shared with
    # macro-time `default:`/`example:` checking so a default cannot be held
    # to a different reading of absence than the request it stands in for.
    def absent_value?(value)
      value.nil? || (value.is_a?(String) && value.empty?)
    end

    # An `in:` list as the runtime holds it: every member cast by the field's
    # own type, because included_in? compares the CAST request value against
    # it. Comparing against the members as authored meant `in: %i[draft
    # published]` on a :string field (and `in: %w[1 2 3]` on an :integer one)
    # held values no cast could ever produce, and rejected every request.
    #
    # `normalize:` is deliberately not applied — it rewrites what a client
    # sent, not what the contract author wrote. Duplicates the cast collapses
    # ("1" and 1 on an :integer) are dropped, and a Set stays a Set, so an
    # author who chose one for its O(1) include? keeps it. A nil member is
    # dropped on a nullable field, where an explicit null is accepted before
    # in: is ever consulted; anywhere else it is a member no value can equal,
    # and is an error like any other.
    #
    # `members` is what in_list returned. Returns [:ok, cast, published] —
    # `published` being what an exported enum lists, see published_in_member
    # — or [:error, offending_member, code]. Shared by ContractBuilder and the
    # RSpec matcher's `within` chain so the two cannot read a list differently.
    def cast_in_members(type, members, nullable: false)
      pairs = []
      members.each do |member|
        next if member.nil? && nullable

        status, value = cast_in_member(type, member)
        return [:error, member, value] unless status == :ok

        pairs << [value, published_in_member(type, member, value)]
      end
      pairs = pairs.uniq(&:first)
      cast_members = pairs.map(&:first)
      [:ok, members.is_a?(Set) ? cast_members.to_set : cast_members, pairs.map(&:last)]
    end

    # The members of an `in:` that is a LIST, or nil when it is not one.
    # Only Array, Set, Hash and Enumerator count, and only when the object
    # answers with the collection's ordinary include? — not one a Hash,
    # Array or Set SUBCLASS overrides (a case-insensitive allowlist, a fuzzy
    # Set, a registry matching some other way entirely). `case allowed; when
    # Hash ...` matches with ===, which for a Class is is_a?, so a subclass
    # would otherwise match its ancestor's branch and have its override
    # silently discarded — read for its raw keys/elements instead, which can
    # invert which values it actually accepts. It is left opaque instead,
    # exactly like any other object whose include? is the point (see
    # resolve_in!) and enumerating it may be expensive (a DB-backed
    # registry).
    #
    # So the test is which module OWNS include?, not the object's exact
    # class. A subclass that keeps its base's include? answers exactly what
    # its keys or elements say, and is a list like its base. Rails'
    # `config_for(:plans)` returns one, an ActiveSupport::OrderedOptions:
    # an exact-class test left it opaque, so `include?("pro")` asked about
    # its Symbol keys and every request was refused.
    #
    # A Hash lists its KEYS, which is what Hash#include? asks about — the
    # Rails enum idiom, `in: Post.statuses` — and, like a Set, is stored as a
    # Set, so membership stays O(1) per request.
    # ActiveSupport::HashWithIndifferentAccess is the one include? override
    # accepted anyway: it only canonicalises the argument (String/Symbol)
    # before the SAME key lookup, so its keys are still exactly its members
    # — and it is what a Rails enum's own reader (`Post.statuses`) actually
    # returns.
    # Enumerator::Lazy is the same story on the Enumerator side: Lazy
    # overrides chain methods like map and select, but not include?, so it
    # is still read as a list — and forced to an Array here, once, since
    # left lazy it would be cast on every request instead of at class load.
    def in_list(allowed)
      case allowed
      when Hash then allowed.keys.to_set if include_from?(allowed, Hash, ActiveSupport::HashWithIndifferentAccess)
      when Set then allowed if include_from?(allowed, Set)
      when Array then allowed.to_a if include_from?(allowed, Array)
      when Enumerator then allowed.to_a if include_from?(allowed, Enumerator)
      end
    end

    # Whether `allowed` answers include? as one of `bases` itself does. What
    # is compared is the owner the BASE class reports, not a literal class:
    # a gem that prepends a module defining include? into Array, Hash or Set
    # (an instrumenting one) makes that module the owner for every instance,
    # and a test against the literal class then read every plain
    # `in: %i[draft published]` as an object with an include? of its own,
    # used it as given, and refused "draft". A prepended module is the
    # base's own include?; a subclass, a singleton method or an `extend`
    # still has a different owner.
    def include_from?(allowed, *bases)
      owner = allowed.method(:include?).owner
      bases.any? { |base| base.instance_method(:include?).owner == owner }
    end

    # A Symbol is read as its String: it is how Ruby spells a constant
    # string, and a request never carries one, so no cast accepts it as is.
    def cast_in_member(type, member)
      member = member.to_s if member.is_a?(Symbol)
      return instant_as_date(member) if type == :date && (member.is_a?(Time) || member.is_a?(DateTime))

      status, value = cast(type, member)
      return [status, value] unless status == :ok && finer_than_nanosecond?(type, member, value)

      [:error, "finer than a nanosecond, so it never equals a request; round it, e.g. with .round(9)"]
    end

    # Whether `raw`, authored as a Time-like `in:` member of a :datetime
    # field and cast to `cast_value`, holds more than the nine digits the
    # export prints. A String `in:` member is exempt: it is cast exactly as a
    # request sending it is, and published as written (see
    # published_in_member), so whatever precision it spells is reachable.
    def finer_than_nanosecond?(type, raw, cast_value)
      type == :datetime && !raw.is_a?(String) && !whole_nanoseconds?(cast_value)
    end

    # An authored `default:` or `example:` is held to the same rule as an
    # `in:` member: the exported schema prints it to nine digits, so a value
    # finer than that was published as a different instant than the action
    # got for an omitted field, and a client sending the published default
    # was not sending the default. Unlike an `in:` member, a String is NOT
    # exempt here: a default or example is stored as the cast Time and
    # exported from that, never as written, so "...00.1234567891Z" printed
    # as .123456789Z. `outcome` is the cast's [status, value].
    def refuse_finer_than_nanosecond(type, outcome)
      return outcome unless outcome.first == :ok && type == :datetime && !whole_nanoseconds?(outcome.last)

      [:error, "finer than a nanosecond, so the export publishes a different instant; round it, e.g. with .round(9)"]
    end

    # A request's fraction of a second is a finite decimal, and the export
    # prints a member to at most nine digits, so a member that is not a whole
    # number of nanoseconds — Time.at(1.1) holds 1.10000000000000008881...,
    # Time.utc(..., Rational(1, 3)) a third — was published as an enum value
    # the server refuses and could never be matched. The :datetime analogue
    # of instant_as_date. Only for a Time-like member: a String member is
    # cast exactly as a request sending it is, and published as written, so
    # whatever precision it spells is reachable.
    def whole_nanoseconds?(time)
      (time.subsec * 1_000_000_000).denominator == 1
    end

    # A Time or DateTime member of a :date field. ActiveSupport compares one
    # with a Date as INSTANTS, the Date standing for its midnight UTC, so
    # that instant is the only one that ever equalled a request's date. It
    # is read as that UTC date; any other instant never matched anything,
    # and is refused like any member no request could equal. cast_date
    # reads it the same way (date_of_instant); this only gives the
    # class-load error a reason where a request gets `invalid_type`.
    def instant_as_date(member)
      date = date_of_instant(member)
      date ? [:ok, date] : [:error, "not midnight UTC of an existing day, so it never equals a date"]
    end

    # What an exported enum lists for one member: the cast value, re-encoded
    # as JSON — except a :datetime member authored as a String, which is
    # published AS WRITTEN. Re-encoding a cast Time prints whole seconds, so
    # "2026-09-05T10:00:00.25Z" was published as "…10:00:00Z", a value the
    # server refuses. The authored String went through the very cast a request
    # does, so the server accepts it by construction. A :date member is
    # re-encoded: a Date has no digits to lose, and the String as written
    # ("Sep 6, 2026", "2026-09-05T00:00:00Z") is a date the server reads but
    # not one `format: date` accepts, so it is published as the YYYY-MM-DD
    # the server compares against.
    def published_in_member(type, member, value)
      member.is_a?(String) && type == :datetime ? member : value
    end

    # Range#include? walks discrete ranges; cover? is the O(1) bounds check
    # and the right semantics for validation.
    def included_in?(allowed, value)
      allowed.is_a?(Range) ? allowed.cover?(value) : allowed.include?(value)
    end

    def length_ok?(spec, length)
      spec.is_a?(Range) ? spec.cover?(length) : spec == length
    end
  end

  # Builds the frozen field list from the permit_params block. Every
  # declaration is validated eagerly: a bad contract is a programmer error and
  # should fail at class load, not at request time.
  class ContractBuilder
    SCALAR_OPTS = %i[in format length default normalize validate virtual sensitive transform message desc example
                     nullable].freeze
    FILE_REFUSED_OPTS = %i[in format length default normalize example].freeze
    NESTED_OPTS = %i[virtual sensitive message desc nullable].freeze
    JSON_OPTS   = %i[length max_depth default validate virtual sensitive transform message desc example
                     nullable].freeze
    ARRAY_OPTS  = %i[of length default validate virtual sensitive required transform message desc example
                     nullable].freeze

    # One value of each scalar type as a cast produces it, for asking whether
    # an `in:` Range's endpoints can be compared with that type at all.
    RANGE_PROBES = {
      string: "", integer: 0, float: 0.0, decimal: BigDecimal("0"), boolean: true,
      date: Date.new(2000, 1, 1), datetime: Time.utc(2000)
    }.freeze

    attr_reader :finalizer

    def initialize
      @fields = []
      @finalizer = nil
    end

    def build(&)
      instance_eval(&)
      @fields.map(&:freeze).freeze
    end

    # Post-validation reshaping of the whole contract — see the module
    # comment. Once per contract, top level only.
    def finalize(&block)
      raise ArgumentError, "#{LABEL}: finalize requires a block" unless block
      raise ArgumentError, "#{LABEL}: finalize may only be declared once per contract" if @finalizer

      @finalizer = block
    end

    # `required :name` defaults the type to :string. A block instead of a
    # type declares a nested hash of sub-fields.
    def required(name, type = nil, **opts, &)
      add_field(name, type, required: true, opts: opts, &)
    end

    def optional(name, type = nil, **opts, &)
      add_field(name, type, required: false, opts: opts, &)
    end

    # Array of scalars (`of:`, default :string) or, with a block, an array
    # of nested hashes. Optional unless `required: true`; `length:`
    # constrains the element COUNT.
    def array(name, **opts, &block)
      name = field_name!(name)
      assert_opts!(name, opts, ARRAY_OPTS)
      required = opts.delete(:required) ? true : false
      refuse_file_opts!(name, opts.keys & %i[default example], FILE_TYPE) if opts[:of]&.to_sym == FILE_TYPE

      field = { name: name, kind: :array, required: required, **opts }
      if field[:required] && field.key?(:default)
        raise ArgumentError, "#{LABEL}: field :#{name} is required and cannot have a :default (default implies optional)"
      end

      if block
        raise ArgumentError, "#{LABEL}: array :#{name} takes of: OR a block, not both" if opts.key?(:of)

        field[:fields] = cascade_sensitive(nested_fields!(name, &block), field[:sensitive])
        field.delete(:of)
      else
        field[:of] = scalar_type!(name, opts[:of] || :string)
      end
      validate_length!(name, field[:length]) if field.key?(:length)
      validate_callable!(name, :validate, field[:validate]) if field.key?(:validate)
      validate_callable!(name, :transform, field[:transform]) if field.key?(:transform)
      validate_array_authored_value!(field, :default) if field.key?(:default)
      validate_array_authored_value!(field, :example) if field.key?(:example)
      validate_message!(field)
      freeze_desc!(field)
      @fields << field
    end

    # Splice a reusable field group in at this point — the same fields, in the
    # same order, as if they had been typed here. Works at the top level of a
    # contract, inside a nested or array block, and inside another group.
    #
    #   permit_params :create, root: :user do
    #     required :name, :string
    #     optional :address do
    #       use AddressFields
    #     end
    #   end
    #
    # `optional: true` relaxes every spliced field, which is how an update
    # contract reuses a create contract: nothing is mandatory, and types and
    # bounds all still apply. It drops each relaxed field's `default:` too. A
    # default is filled in for every request that omits the field, so on a
    # PATCH it would overwrite the column the client left alone: `default:
    # "free"` reset every "pro" user who only renamed themself. It relaxes
    # the TOP LEVEL only — if a client sends an address at all, the
    # address's own required sub-fields and defaults still hold.
    #
    # `only:`/`except:` select a subset, in the group's own order. Naming a
    # field the group doesn't declare is a class-load error, so a typo cannot
    # silently drop a field. A field declared twice still raises, so
    # overriding one field of a group is deliberate: `use G, except: [:city]`
    # and then declare `:city` yourself.
    def use(group, only: nil, except: nil, optional: false)
      fields = select_group_fields!(group_fields!(group), only: only, except: except)
      fields = fields.map { |field| field.except(:default).merge(required: false).freeze } if optional
      fields.each do |field|
        field_name!(field[:name])
        @fields << field
      end
      nil
    end

    private

    # A Contract is usable as a group because it answers #fields — but its
    # finalize is not a field, so splicing would drop the contract's
    # cross-field rule: a standalone Booking contract rejecting an ends_on
    # before its starts_on, used by a controller that then accepts it. That
    # is the drift `use` exists to prevent, so it is refused here, loudly,
    # the way a field group's own finalize is. Also under only:/except: — a
    # finalize is opaque, so there is no part of it to keep — which the
    # message says, since that is the first thing a user tries.
    def group_fields!(group)
      if group.is_a?(Contract) && group.rule[:finalize]
        raise ArgumentError, "#{LABEL}: use cannot carry a Permittable::Contract's finalize, so the contract's " \
                             "cross-field rule would be silently dropped. Selecting fields with only:/except: " \
                             "does not lift this: the finalize cannot be split, so it is refused for any part " \
                             "of the contract. To share both, declare the fields in a Permittable.fields " \
                             "group that the contract and this block each use, and declare finalize in each"
      end
      return group.fields if group.respond_to?(:fields)

      raise ArgumentError, "#{LABEL}: use expects a field group (Permittable.fields { ... }) or anything " \
                           "answering #fields, such as a Permittable::Contract — got #{group.class}"
    end

    def select_group_fields!(fields, only:, except:)
      raise ArgumentError, "#{LABEL}: use takes only: OR except:, not both" if only && except

      if only || except
        wanted = assert_group_names!(fields, only || except, only ? "only" : "except")
        fields = only ? fields.select { |f| wanted.include?(f[:name]) } : fields.reject { |f| wanted.include?(f[:name]) }
      end
      return fields unless fields.empty?

      raise ArgumentError, "#{LABEL}: use selects no fields from the group"
    end

    def assert_group_names!(fields, names, label)
      wanted = Array(names).map(&:to_sym)
      declared = fields.map { |f| f[:name] }
      missing = wanted - declared
      return wanted if missing.empty?

      raise ArgumentError, "#{LABEL}: use #{label}: names #{missing.map(&:inspect).join(', ')}, which the group " \
                           "does not declare (it declares: #{declared.map(&:inspect).join(', ')})"
    end

    def add_field(name, type, required:, opts:, &block)
      name = field_name!(name)
      if block
        raise ArgumentError, "#{LABEL}: :#{name} takes a type OR a nested block, not both" if type

        assert_opts!(name, opts, NESTED_OPTS)
        field = { name: name, kind: :nested, required: required,
                  fields: nested_fields!(name, &block), **opts }
        field[:fields] = cascade_sensitive(field[:fields], field[:sensitive])
        validate_message!(field)
        freeze_desc!(field)
      elsif type&.to_sym == JSON_TYPE
        assert_opts!(name, opts, JSON_OPTS)
        # `type:` is carried alongside `kind:` so the same `as(:json)` matcher
        # chain and the same error wording work as for a scalar.
        field = { name: name, kind: :json, required: required, type: JSON_TYPE, **opts }
        validate_json_opts!(field)
      else
        assert_opts!(name, opts, SCALAR_OPTS)
        field = { name: name, kind: :scalar, required: required,
                  type: scalar_type!(name, type || :string, [*SCALAR_TYPES, JSON_TYPE]), **opts }
        validate_scalar_opts!(field)
      end
      @fields << field
    end

    def field_name!(name)
      name = name.to_sym
      raise ArgumentError, "#{LABEL}: field :#{name} is declared twice in the same contract" if @fields.any? { |f| f[:name] == name }

      name
    end

    def assert_opts!(name, opts, allowed)
      unknown = opts.keys - allowed
      return if unknown.empty?

      raise ArgumentError,
            "#{LABEL}: unknown option(s) #{unknown.map(&:inspect).join(', ')} for field :#{name} " \
            "(allowed: #{allowed.map(&:inspect).join(', ')})"
    end

    # `listed` is what the message names: a field also takes :json, an array's
    # `of:` does not. :json is handled before this is reached, so only the text differs.
    def scalar_type!(name, type, listed = SCALAR_TYPES)
      type = type.to_sym
      return type if SCALAR_TYPES.include?(type)

      raise ArgumentError, "#{LABEL}: field :#{name} has unknown type :#{type} " \
                           "(supported: #{listed.join(', ')})"
    end

    def nested_fields!(name, &)
      builder = ContractBuilder.new
      fields = builder.build(&)
      raise ArgumentError, "#{LABEL}: nested field :#{name} declares no sub-fields" if fields.empty?
      if builder.finalizer
        raise ArgumentError, "#{LABEL}: finalize is only available at the top level of a contract (found inside :#{name})"
      end

      fields
    end

    # `sensitive: true` on a nested or array field CASCADES to every field
    # inside it, and the cascade is resolved HERE, at class load, so that
    # `field[:sensitive]` stays the single source of truth every reader
    # consults: the filter registry, the exported schema's `writeOnly`, and
    # the RSpec matcher's `.sensitive` chain. Resolving it privately inside
    # the registry walk would have redacted a cascaded child at runtime
    # while the schema and the matcher went on calling it public.
    #
    # It has to cascade: ActiveSupport::ParameterFilter recurses into Hash
    # and Array values itself and consults proc filters only for the LEAVES,
    # handing each one the leaf's own key and never the path that led there.
    # So registering only `payment` is asked about `card_number`, which it
    # does not match, and redacts nothing inside the container.
    #
    # A sub-field opts out with an explicit `sensitive: false`, because
    # matching is a case-insensitive SUBSTRING match and cascading a generic
    # name (:id, :name) would redact every parameter app-wide that contains
    # it. Only `false` opts out; `sensitive: nil` reads as "not stated" and
    # still inherits.
    def cascade_sensitive(fields, inherited)
      updated = fields.map { |field| cascade_field_sensitive(field, inherited) }
      updated.zip(fields).all? { |new_field, old| new_field.equal?(old) } ? fields : updated.freeze
    end

    def cascade_field_sensitive(field, inherited)
      declared = field[:sensitive]
      effective = declared.nil? ? inherited : declared
      children = field[:fields] ? cascade_sensitive(field[:fields], effective) : nil
      unchanged = (effective ? declared == true : declared == false || !field.key?(:sensitive)) &&
                  (children.nil? || children.equal?(field[:fields]))
      return field if unchanged

      updated = field.merge(sensitive: effective)
      updated[:fields] = children if children
      updated.freeze
    end

    def validate_scalar_opts!(field)
      name = field[:name]
      refuse_file_opts!(name, field.keys & FILE_REFUSED_OPTS, FILE_TYPE) if field[:type] == FILE_TYPE
      if field[:required] && field.key?(:default)
        raise ArgumentError, "#{LABEL}: field :#{name} is required and cannot have a :default (default implies optional)"
      end

      resolve_in!(field) if field.key?(:in)
      validate_string_only_opts!(field)
      validate_length!(name, field[:length]) if field.key?(:length)
      validate_required_length!(field)
      validate_callable!(name, :validate, field[:validate]) if field.key?(:validate)
      validate_callable!(name, :transform, field[:transform]) if field.key?(:transform)
      resolve_format!(field)
      resolve_normalizer!(field)
      validate_authored_value!(field, :default)
      validate_authored_value!(field, :example)
      validate_message!(field)
      freeze_desc!(field)
    end

    # `in:` is a Range (bounds-checked with cover?), a list of values, or an
    # object of the host's own that answers include? — kept exactly as given,
    # since nothing here can know what it accepts. It used to be anything
    # answering include?, which let a String through, and String#include? is
    # a SUBSTRING test: `in: "free pro"` accepted "e", "fr" and "ee p". A
    # String is refused here, along with anything answering neither.
    #
    # A list (see Coercion.in_list — a Hash lists its keys) is stored cast by
    # the field's type (see Coercion.cast_in_members), so request-time
    # matching, the exported enum, the RSpec matcher and the column guard's
    # enum rule all read the members the runtime compares against. A member
    # no request value could ever equal is a contract mistake, and fails here
    # rather than as an `inclusion` on every request.
    #
    # An empty list or a reversed Range is refused for the same reason, but
    # an object used as given is not asked: it is read on every request, so
    # a live registry that is empty now (filled in an initializer or
    # `after_initialize`, after `eager_load!` has run this) is the very use
    # the README recommends it for.
    def resolve_in!(field)
      name = field[:name]
      allowed = field[:in]
      if allowed.is_a?(Range)
        assert_comparable_range!(field, allowed)
        assert_satisfiable!(name, :in, allowed)
      elsif (members = Coercion.in_list(allowed))
        cast_in_members!(field, members)
        assert_satisfiable!(name, :in, field[:in])
      elsif allowed.is_a?(String) || !allowed.respond_to?(:include?)
        raise ArgumentError, "#{LABEL}: :in for field :#{name} must be a Range, a list of values (an Array, Set, " \
                             "or a Hash read as its keys), or an object answering include? " \
                             "(got #{allowed.inspect})#{string_in_hint(allowed)}"
      end
    end

    # An `in:` that is neither a Range nor a list the gem read and cast
    # itself, so one resolve_in! kept exactly as given: its contents are the
    # host's, and unknown at class load.
    def live_in?(field)
      allowed = field[:in]
      !allowed.nil? && !allowed.is_a?(Range) && Coercion.in_list(allowed).nil?
    end

    def string_in_hint(allowed)
      return "" unless allowed.is_a?(String)

      " — String#include? would accept any substring; list the values instead, e.g. in: %w[#{allowed}]"
    end

    # `published` is stored only where it differs from the cast members (a
    # String-authored :datetime member), so it is read as an override.
    def cast_in_members!(field, members)
      status, cast, published = Coercion.cast_in_members(field[:type], members, nullable: field[:nullable])
      unless status == :ok
        # cast is the offending member here, and published its error code.
        # nil is the one member written on purpose, meaning "null is allowed"
        # — but an absent value never reaches in:, so the fix is worth naming.
        hint = cast.nil? ? " — an absent value never reaches in:; declare nullable: true to accept an explicit null" : ""
        raise ArgumentError, "#{LABEL}: :in for field :#{field[:name]} contains #{cast.inspect}, " \
                             "which is not a valid :#{field[:type]} (#{published})#{hint}"
      end

      field[:in] = freeze_in_members(cast)
      field[:in_published] = freeze_authored(published) unless published == cast.to_a
    end

    def freeze_in_members(members)
      members.is_a?(Set) ? members.to_set { |member| freeze_authored(member) }.freeze : freeze_authored(members)
    end

    # A Range is kept exactly as written, unlike a list: casting its
    # endpoints would change what it means. `0..Float::INFINITY` on a :float
    # and `1.5..3` on an :integer are real bounds whose endpoints no cast
    # accepts, and a :decimal's `0..100` would become BigDecimal endpoints
    # that export as the STRING "0.0" where `minimum` needs a number.
    #
    # What does fail every request is an endpoint the cast value cannot be
    # compared with — `"1".."5"` on an :integer, `1..5` on a :string,
    # `.."9.99"` on a :decimal. cover? then answers false for every value, so
    # that is caught here. The probe asks exactly what cover? will — begin
    # <=> value, then value <=> end — so whatever the host's own <=> allows
    # (ActiveSupport lets a Date range bound a :datetime) is allowed here too.
    def assert_comparable_range!(field, range)
      probe = RANGE_PROBES.fetch(field[:type])
      # A NaN endpoint compares to nothing, by design, whatever it stands
      # beside — not evidence of a wrong-TYPED bound (a String range on an
      # :integer), which is what this check exists to catch. It is left
      # alone here exactly as an infinite endpoint already is (INFINITY
      # compares fine); the exporter separately omits it, since it is
      # never `finite?`.
      # Wrapped in an Array so a `false` endpoint still reads as found.
      stray = if !range.begin.nil? && !nan?(range.begin) && (range.begin <=> probe).nil? then [range.begin]
              elsif !range.end.nil? && !nan?(range.end) && (probe <=> range.end).nil? then [range.end]
              end
      return unless stray

      raise ArgumentError, "#{LABEL}: :in for field :#{field[:name]} is a Range of #{stray.first.class} " \
                           "(#{range.inspect}), which a :#{field[:type]} value cannot be compared with — " \
                           "no value could satisfy it; write the bounds as :#{field[:type]} values"
    end

    def nan?(value)
      value.respond_to?(:nan?) && value.nan?
    end

    def validate_json_opts!(field)
      name = field[:name]
      if field[:required] && field.key?(:default)
        raise ArgumentError, "#{LABEL}: field :#{name} is required and cannot have a :default (default implies optional)"
      end

      validate_length!(name, field[:length]) if field.key?(:length)
      validate_max_depth!(name, field[:max_depth]) if field.key?(:max_depth)
      validate_callable!(name, :validate, field[:validate]) if field.key?(:validate)
      validate_callable!(name, :transform, field[:transform]) if field.key?(:transform)
      validate_json_authored_value!(field, :default)
      validate_json_authored_value!(field, :example)
      validate_message!(field)
      freeze_desc!(field)
    end

    def validate_max_depth!(name, depth)
      return if depth.is_a?(Integer) && depth.positive?

      raise ArgumentError, "#{LABEL}: :max_depth for :#{name} must be a positive Integer"
    end

    # Same rule as a scalar's authored value: a `default:` or `example:` that
    # its own bounds would reject fails at class load. Like an array's, it is
    # read by the request walker itself (see AuthoredValues), so it is checked
    # as a request sending the same hash is. The raw Hash used to be checked
    # instead: `validate: ->(p) { p[:theme] == "dark" }` passed a request's
    # {"theme":"dark"}, which the walker reads indifferently, and refused the
    # same Hash authored as `default:`. And a `validate:` that edits its
    # argument edited the host's own Hash, which a request's deep copy spares.
    #
    # For a `default:` the walker's copy is what is stored, so the action, the
    # export and the RSpec matcher all read what a request sending it would
    # have produced. An `example:` is not: it documents what a client SENDS,
    # so it is validated on that copy but stored as a fresh copy of the value
    # AS AUTHORED (request-shaped, indifferent with String keys), which a
    # `validate:` editing its argument cannot have added a key to or dropped
    # one from. That matches every other example on a contract, which is never
    # processed the way the action would see it.
    def validate_json_authored_value!(field, opt)
      return unless field.key?(opt)
      return if authored_nil!(field, opt)

      # A request sending "" for a nullable :json field is the explicit null
      # the walker reads it as, so a blank authored value is that nil, as a
      # nullable scalar's is (see validate_authored_value!).
      return field[opt] = nil if field[:nullable] && Coercion.absent_value?(field[opt])

      raise ArgumentError, "#{LABEL}: :#{opt} for :#{field[:name]} must be a Hash" unless field[opt].is_a?(Hash)

      status, read = AuthoredValues.read_json(field, field[opt])
      raise ArgumentError, "#{LABEL}: :#{opt} for field :#{field[:name]} violates its own contract (#{read})" unless status == :ok

      field[opt] = freeze_authored(opt == :example ? ActiveSupport::HashWithIndifferentAccess.new(field[opt]) : read)
    end

    # format / length / normalize reason about characters; on any other
    # type they would silently apply to a cast non-String and mislead.
    # An upload is passed through as it came, so what shapes a String or
    # picks a value to stand in for one has nothing to act on. `validate:`
    # is where a size or content-type check belongs.
    def refuse_file_opts!(name, opts, type)
      opt = opts.first
      return unless opt

      raise ArgumentError, "#{LABEL}: :#{opt} is not supported on :#{type} fields (field :#{name} is :#{type}); " \
                           "use validate: for a size or content-type check"
    end

    def validate_string_only_opts!(field)
      return if field[:type] == :string

      %i[format length normalize].each do |opt|
        next unless field.key?(opt)

        raise ArgumentError, "#{LABEL}: :#{opt} is only supported on :string fields (field :#{field[:name]} is :#{field[:type]})"
      end
    end

    def validate_length!(name, length)
      unless length.is_a?(Range) || (length.is_a?(Integer) && !length.negative?)
        raise ArgumentError, "#{LABEL}: :length for :#{name} must be a non-negative Integer or a Range " \
                             "(got #{length.inspect})"
      end
      validate_length_ends!(name, length) if length.is_a?(Range)

      assert_satisfiable!(name, :length, length)
    end

    # A length is a count, so each end of a Range is a non-negative whole
    # number — an Integer, or a Float/Rational/BigDecimal with no fraction
    # (`1..10.0` means ten) — or open: nil, or an infinite Float on its own
    # side (`1..Float::INFINITY` predates endless Ranges). A negative end matched nothing (`..-1`
    # rejected every value, forever, as the client's fault) or meant nothing
    # (`-2..3` is `..3`), and a fractional one exported a minLength/maxLength
    # the JSON Schema metaschema refuses — Ajv rejects the whole document.
    def validate_length_ends!(name, length)
      ok = length_end?(length.begin, -Float::INFINITY) && length_end?(length.end, Float::INFINITY)
      return if ok

      raise ArgumentError, "#{LABEL}: :length for :#{name} must have non-negative whole-number ends " \
                           "(got #{length.inspect}); leave an end off for no bound, e.g. 1.. or ..80"
    end

    def length_end?(value, open)
      return true if value.nil? || value == open
      return false unless value.is_a?(Numeric) && value.real? && value.finite?

      !value.negative? && value == value.to_i
    end

    # A reversed Range (5..2), an exclusive Range with equal endpoints
    # (3...3), or an empty set (in: []) excludes every value there is, so the
    # field it bounds can never validate. That used to surface as every
    # request to the action failing on that field — a contract mistake
    # reported as a client error, once per request, forever. Endless and
    # beginless Ranges are legitimate bounds, and endpoints that cannot be
    # compared are left alone rather than guessed at.
    def assert_satisfiable!(name, opt, bound)
      return unless unsatisfiable?(bound)

      raise ArgumentError, "#{LABEL}: :#{opt} for :#{name} is empty (#{bound.inspect}) — no value can satisfy it"
    end

    def unsatisfiable?(bound)
      return bound.empty? if bound.respond_to?(:empty?)
      return false unless bound.is_a?(Range) && bound.begin && bound.end

      comparison = bound.begin <=> bound.end
      return false if comparison.nil?

      bound.exclude_end? ? !comparison.negative? : comparison.positive?
    end

    # "" is ABSENT and an absent required field violates as missing, so a
    # required string can never validly be empty: a maximum length of 0
    # leaves it nothing at all to accept. The exported schema already said
    # so — minLength 1 alongside maxLength 0 — while nothing refused the
    # declaration that produced it.
    def validate_required_length!(field)
      spec = field[:length]
      return unless field[:required] && spec
      return unless Coercion.length_ok?(spec, 0) && !Coercion.length_ok?(spec, 1)

      raise ArgumentError, "#{LABEL}: :length for :#{field[:name]} is 0 on a required field — an absent or " \
                           "empty value already violates as missing, so nothing could satisfy it"
    end

    def validate_callable!(name, opt, value)
      return if value.respond_to?(:call)

      raise ArgumentError, "#{LABEL}: :#{opt} for field :#{name} must be callable"
    end

    # A Symbol (or String) `format:` names a preset; a Regexp is used as
    # given. Resolving here means request-time matching stays a plain
    # Regexp#match?, and an authored `default:`/`example:` is checked against
    # the resolved pattern like any other. The preset NAME is kept on the
    # field so exporters and the RSpec matcher can speak in presets.
    def resolve_format!(field)
      preset = field[:format]
      return if preset.nil? || preset.is_a?(Regexp)

      unless preset.is_a?(Symbol) || preset.is_a?(String)
        raise ArgumentError, "#{LABEL}: :format for field :#{field[:name]} must be a Regexp or a preset name " \
                             "(presets: #{FORMATS.keys.join(', ')})"
      end

      spec = FORMATS.fetch(preset.to_sym) do
        raise ArgumentError, "#{LABEL}: unknown :format preset :#{preset} for field :#{field[:name]} " \
                             "(presets: #{FORMATS.keys.join(', ')}, or pass a Regexp)"
      end
      field[:format_name] = preset.to_sym
      field[:format] = spec[:pattern]
    end

    def resolve_normalizer!(field)
      normalizer = field[:normalize]
      return if normalizer.nil?
      return if normalizer.respond_to?(:call) && !normalizer.is_a?(Symbol)

      field[:normalize] = NORMALIZERS.fetch(normalizer.to_sym) do
        raise ArgumentError, "#{LABEL}: unknown :normalize preset :#{normalizer} for field :#{field[:name]} " \
                             "(presets: #{NORMALIZERS.keys.join(', ')}, or pass a Proc)"
      end
    end

    # An authored value (`default:`, or a documentation `example:`) must
    # satisfy the field's own contract — catching a lie at class load beats
    # shipping it to every request (or publishing it in generated docs) —
    # which is checked here by normalizing and casting it, same as a request's
    # value. `default: "  free  "` with `normalize: :squish` is checked as
    # "free"; `default: "18"` on an :integer is checked as 18.
    #
    # What is STORED from that differs by whether the field has `transform:`.
    # With none, the cast result is stored — the form a request sending the
    # same value gets, and what used to be thrown away: `default: "18"` used
    # to be handed to every request omitting it as the String "18", and
    # `:boolean, default: "false"` gave the app a truthy String.
    # With a `transform:`, a default is stored exactly AS AUTHORED instead —
    # `transform:` never runs on a default (see AuthoredValues), so casting it
    # here would silently change its type out from under an author who, per
    # the README, writes such a default in the shape the action should
    # receive: `default: 25` beside `transform: ->(v) { v.to_i }` on a
    # :string field means the app gets the Integer 25 either way, whether the
    # request sent "25" (cast then transformed) or omitted the field
    # (authored as the already-final Integer).
    #
    # An `example:` is cast either way. It documents what a client SENDS and
    # never reaches the action, so that reason does not apply to it: under
    # `transform:` it used to be published uncast, `"type": "integer",
    # "examples": ["18"]`, the very lie the cast exists to stop.
    #
    # The one rule not checked is `in:` when it is an object used as given
    # (see resolve_in!): a live registry is empty at class load, so
    # `in: LIVE, default: "order.paid"` would be refused for a member it will
    # hold by the first request. What it will contain is unknown then, so its
    # `include?` is not asked; every other rule is still checked.
    def validate_authored_value!(field, opt)
      return unless field.key?(opt)
      return if authored_nil!(field, opt)

      # Copied first, like a request's String, so a mutating `normalize:`
      # proc cannot rewrite the host's own literal.
      authored = field[opt].is_a?(String) ? field[opt].dup : field[opt]
      value = Coercion.apply_normalize(field[:normalize], authored)
      # The walker's absence rule: on a nullable field a value that reads as
      # absent ("" or one normalizing to "") is the explicit nil a request
      # sending it gets, with nothing to cast or check — as an array's
      # nullable sub-field already reads it (see AuthoredValues).
      status, result = if field[:nullable] && Coercion.absent_value?(value)
                         [:ok, nil]
                       else
                         Coercion.refuse_finer_than_nanosecond(
                           field[:type], Coercion.check_scalar(live_in?(field) ? field.except(:in) : field, value)
                         )
                       end
      raise ArgumentError, "#{LABEL}: :#{opt} for field :#{field[:name]} violates its own contract (#{result})" unless status == :ok

      field[opt] = freeze_authored(opt == :default && field[:transform] ? field[opt] : result)
    end

    # An array's authored value is validated by the REQUEST walker itself
    # (see AuthoredValues) exactly as validate_authored_value! validates a
    # scalar's: elements cast, nested hashes and arrays read at every depth, a
    # sub-field's own default: filled in, `""` on a nullable sub-field made
    # the explicit nil a request would get, keys the block does not declare
    # dropped (as `unknown: :ignore` drops them), and the array's own
    # `validate:` run over the result. A hand-rolled one-level check used to
    # cast only the top level of each element, and got every one of those
    # wrong.
    #
    # What is STORED for a default follows the same split as a scalar's:
    # without `transform:`, the walker's read (exactly what a request sending
    # it gets); with one, the array exactly AS AUTHORED — the walker still
    # runs, so a declaration mistake (an element `validate:` refuses, a
    # sub-field default out of bounds) still fails at class load, but its
    # cast result is discarded rather than stored. The array's OWN
    # `transform:` is deliberately never run on a default either way. A
    # SUB-FIELD's `transform:` still runs during that walk, so "the walker's
    # read" above really is what an equivalent request produces: all of them
    # when the array has no `transform:` of its own, and, when it has one,
    # those below an array declaring `validate:`, the only readers of their
    # output (a request runs sub-field transforms, then that `validate:`,
    # then the array's own transform) — see AuthoredValues.
    #
    # An `example:` is validated the same way, as a request would be, but what
    # is STORED is a second read of it exactly as a client SENDS it: cast and
    # normalized, with no `transform:` run at any depth and no sub-field
    # `default:` filled in. Read through a sub-field's transform,
    # `[{ price: "9.99" }]` under `transform: ->(d) { (d * 100).to_i }` was
    # published as `[{ "price": 999 }]`: 100 times the price, and a `tags`
    # split into an Array the server refuses. The two reads cannot be one: an
    # array-level `validate:` must see the transformed sub-fields a request
    # hands it (`i[:tags].is_a?(Array)`), so the validating read keeps them,
    # and the stored read, which runs no `validate:`, discards them.
    #
    # The transforming read exists only for that `validate:`, so it runs only
    # when one could consume it. Anywhere else its output is thrown away, yet
    # it would still call app code at class load: `optional :id, :string,
    # transform: ->(s) { Account.find(s) }` under an `example:` hit the
    # database, or raised, at boot. Only an array carries a `validate:` that
    # sees its transformed children: a scalar's or a :json field's runs on
    # its own value before its own transform, and a nested hash takes none.
    # Without one, the as-sent read both validates and is stored.
    def validate_array_authored_value!(field, opt)
      value = field[opt]
      return if authored_nil!(field, opt)
      raise ArgumentError, "#{LABEL}: :#{opt} for array :#{field[:name]} must be an Array" unless value.is_a?(Array)

      as_sent = opt == :example && !array_validate_in?(field)
      read, violations = AuthoredValues.read_array(field, value, as_sent: as_sent)
      unless violations.empty?
        raise ArgumentError, "#{LABEL}: :#{opt} for array :#{field[:name]} violates its own contract: " \
                             "#{AuthoredValues.summary(violations)}"
      end

      read, = AuthoredValues.read_array(field, value, as_sent: true) if opt == :example && !as_sent
      field[opt] = freeze_authored(opt == :default && field[:transform] ? value : read)
    end

    # Whether `field`, or any array or nested hash below it, declares an
    # array-level `validate:`.
    def array_validate_in?(field)
      return true if field[:kind] == :array && field[:validate]

      Array(field[:fields]).any? { |sub| array_validate_in?(sub) }
    end

    # A contract is frozen data, but `@fields.map(&:freeze)` freezes only the
    # field hashes — an authored `default:` or `example:` value stayed
    # mutable, and HashWithIndifferentAccess hands a non-frozen Array (and
    # any String) to the result BY REFERENCE. So one request appending to
    # `permitted_params[:tags]` corrupted the default for every later request
    # in the process. Freezing a COPY fixes that without freezing an object
    # the host app passed in and may still be using.
    def freeze_authored(value)
      deep_freeze(value.deep_dup)
    end

    def deep_freeze(value)
      case value
      when Hash
        value.each_pair do |key, element|
          deep_freeze(key)
          deep_freeze(element)
        end
      when Array then value.each { |element| deep_freeze(element) }
      end
      value.freeze
    end

    # An authored nil is only meaningful on a nullable field, where it says
    # "absent means clear" (PUT semantics) rather than "no default". On any
    # other field it is a value nil could never satisfy, so it fails at class
    # load with the fix named.
    def authored_nil!(field, opt)
      return false unless field[opt].nil?
      return true if field[:nullable]

      raise ArgumentError,
            "#{LABEL}: :#{opt} for field :#{field[:name]} is nil but the field is not nullable — " \
            "declare nullable: true to make an explicit null part of the contract"
    end

    # `desc:` is exported as the schema's `description`, and was handed out
    # by reference: a caller appending to a generated document's
    # description (" (deprecated)", a gsub! for localisation) rewrote the
    # contract inside the frozen rule, and every later export in the process
    # carried the edit. Frozen as a copy, like message:, default: and
    # example:, so the host's own String is left as it passed it. The
    # exporters hand out an unfrozen `dup` of it, so editing a generated
    # document in place works and still cannot reach the contract.
    def freeze_desc!(field)
      field[:desc] = freeze_authored(field[:desc]) unless field[:desc].nil?
    end

    # `message:` customizes what the client reads for a violation on this
    # field: one String covering every code, or a Hash of code => String
    # (codes without an entry keep the default rendering). Keys are
    # normalized to Symbols here so request-time resolution is a plain
    # lookup.
    def validate_message!(field)
      spec = field[:message]
      return if spec.nil?

      if spec.is_a?(String)
        field[:message] = freeze_authored(spec)
        return
      end

      valid_hash = spec.is_a?(Hash) && !spec.empty? &&
                   spec.all? { |code, text| (code.is_a?(Symbol) || code.is_a?(String)) && text.is_a?(String) }
      unless valid_hash
        raise ArgumentError, "#{LABEL}: :message for field :#{field[:name]} must be a String " \
                             "or a Hash of violation code => String (e.g. { missing: \"is required\" })"
      end

      field[:message] = freeze_authored(spec.transform_keys(&:to_sym))
    end
  end

  # The `self` a finalize block runs on. Deliberately bare — no controller
  # delegation — so a contract cannot grow request-state dependencies; its
  # whole vocabulary is the hash it receives plus `violate!`.
  class FinalizeRunner
    # `param_messages` is the host's identity-keyed record of the violations
    # whose message spells the param itself (see permittable_violation_summary).
    def initialize(violations, param_messages = nil)
      @violations = violations
      @param_messages = param_messages
    end

    # Records ONE violation and halts the finalize block immediately (the
    # code after a violate! call never runs, so it can assume the checked
    # invariant). The contract then fails as a normal 422. An optional
    # message: rides along into the violation detail, same as a field's
    # `message:` option.
    def violate!(param, code, message: nil)
      entry = { param: param.to_s, code: code.to_s }
      # Same resolution order as field violations: explicit message, then
      # the app's I18n copy for the code, then the bare shape.
      resolved, names_param = message ? [message.to_s, false] : Permittable.default_message_and_param_use(code, param: entry[:param])
      entry[:message] = resolved if resolved
      @param_messages[entry] = true if names_param && @param_messages
      @violations << entry
      throw :permittable_finalize_halt
    end
  end

  class_methods do
    # Declare a params contract. No positional actions = catch-all for the
    # whole controller. Repeatable; the LAST rule matching the request's
    # action wins.
    #
    #   root:    key to unwrap first (`require(:user)` equivalent); false
    #            (default) reads top-level params. Missing root renders 400.
    #            Exactly one key: a rooted contract never sees the root's
    #            siblings (like `require(:user).permit`), so to accept
    #            several top-level envelopes stay rootless and declare one
    #            nested block per key.
    #   model:   a model class (or `true` to infer from controller_name)
    #            enabling the schema-drift check on every non-virtual scalar
    #            field.
    #   unknown: :ignore (default) / :log / :error — what to do with
    #            undeclared keys, at every nesting level.
    #   enforce: false (default) validates lazily on the first
    #            permitted_params call; true validates in a before_action.
    #   mode:    nil (default) follows Permittable.mode; :enforce rejects
    #            violating requests; :monitor reports them and passes the
    #            uncast, declared-keys-only params through (see MONITOR MODE
    #            in the module comment).
    #   desc:    documentation only — carried on the rule for exporters
    #            (Permittable::OpenAPI); the runtime never reads it.
    def permit_params(*actions, root: false, model: nil, unknown: :ignore, enforce: false, mode: nil, desc: nil, &block)
      raise ArgumentError, "#{LABEL}: permit_params requires a block declaring the contract fields" unless block

      unless root.nil? || root == false || root.is_a?(Symbol) || root.is_a?(String)
        raise ArgumentError, "#{LABEL}: :root must be one key (Symbol or String) or false, got #{root.inspect} — " \
                             "to accept several top-level keys, declare a rootless contract with one nested block per key"
      end

      unknown = unknown.to_sym
      raise ArgumentError, "#{LABEL}: :unknown must be one of #{UNKNOWN_MODES.join(', ')}" unless UNKNOWN_MODES.include?(unknown)

      mode = mode&.to_sym
      if mode && !MODES.include?(mode)
        raise ArgumentError, "#{LABEL}: :mode must be one of #{MODES.join(', ')}, or nil to follow Permittable.mode"
      end

      builder = ContractBuilder.new
      fields = builder.build(&block)
      raise ArgumentError, "#{LABEL}: a contract must declare at least one field" if fields.empty?

      permittable_refuse_router_keys!(root, fields)
      model_class = resolve_permit_model(model)
      guard_contract_columns!(model_class, fields) if model_class
      register_sensitive_params(fields)

      rule = { actions: actions.flatten.map(&:to_s).freeze, root: root && root.to_sym,
               model: model_class, unknown: unknown, enforce: !!enforce, mode: mode, fields: fields,
               finalize: builder.finalizer, desc: desc&.deep_dup&.freeze }.freeze
      permittable_register_hooks
      permittable_ensure_runnable!(rule)
      self.permittable_contracts = permittable_contracts + [rule]
    end

    # The LAST declared rule matching `action`, or nil.
    def permit_rule_for(action)
      action = action.to_s
      permittable_contracts.reverse_each.find do |rule|
        rule[:actions].empty? || rule[:actions].include?(action)
      end
    end

    private

    # Rails merges the route's `controller` and `action` into params, and the
    # router's value wins over the body's, so a rootless contract declaring
    # one would silently read the router's, and the exports would still
    # document a body property. A controller only: a standalone
    # Contract has no router, so one may declare them.
    def permittable_refuse_router_keys!(root, fields)
      return unless defined?(::ActionController::Metal) && self < ::ActionController::Metal && !root

      clash = fields.map { |f| f[:name].to_s } & REFUSED_ROOTLESS_KEYS
      return if clash.empty?

      raise ArgumentError,
            "#{LABEL}: a rootless contract cannot declare #{clash.map { |n| ":#{n}" }.join(', ')}: Rails puts the " \
            "route's #{clash.length == 1 ? 'value' : 'values'} there, never the client's. Wrap the fields in " \
            "root: (the client sends them under that key), or rename the param"
    end

    # Registers the rescue_from handler and the before_action the gem relies
    # on, each once per class, as soon as the class can take them. They used
    # to be registered at the include alone, so a bare ActionController::Metal
    # controller that included Permittable BEFORE AbstractController::Callbacks
    # and ActionController::Rescue never got them: an `enforce: true` rule let
    # bad requests through, and a violation escaped as a 500. Called at the
    # include and again at every permit_params, which is where such a class
    # has by now been given its modules. The callback is still registered
    # ahead of any declared after this point (see the README's "Per-request
    # locales").
    def permittable_register_hooks
      if !permittable_rescue_registered && respond_to?(:rescue_from)
        rescue_from InvalidParameters, with: :render_invalid_parameters
        self.permittable_rescue_registered = true
      end
      return if permittable_callback_registered || !respond_to?(:before_action)

      # Registered at the include, and not at the first `permit_params`, when
      # the host has callbacks by then: the README documents
      # `skip_before_action :enforce_params_contract`, and Rails raises when it
      # is asked to skip a callback that is not defined yet. The cost is the
      # order: this check runs before any callback declared after the include,
      # so a locale switch that must cover it is a `prepend_around_action`.
      before_action :enforce_params_contract
      singleton_class.prepend(SkipRecorder) unless singleton_class < SkipRecorder
      self.permittable_callback_registered = true
    end

    # A bare ActionController::Metal controller has neither callbacks nor
    # rescue_from until the app includes them, and a rule that needs one of
    # them would otherwise load and then not run: raise at class load, naming
    # the module. Other hosts (a plain class, a duck) are left as they are.
    # Only the rule's OWN declared mode is read, never Permittable.mode: that
    # is usually set by an initializer, and an app must not stop booting over
    # it. The effective mode can only add a requirement, so an action it makes
    # monitored without a before_action is left to Audit.inert_reason, which reports
    # it as not covered.
    def permittable_ensure_runnable!(rule)
      return unless defined?(::ActionController::Metal) && self < ::ActionController::Metal

      monitored = rule[:mode] == :monitor
      missing = []
      missing << "AbstractController::Callbacks" if (rule[:enforce] || monitored) && !respond_to?(:before_action)
      missing << "ActionController::Rescue" if rule[:enforce] && !monitored && !respond_to?(:rescue_from)
      if missing.empty?
        return unless rule[:enforce] && !monitored && permittable_rescue_inside_callbacks?

        raise ArgumentError,
              "#{LABEL}: permit_params on #{name || inspect}, an ActionController::Metal controller, cannot rescue " \
              "this enforce: true rule: include ActionController::Rescue after AbstractController::Callbacks, " \
              "as ActionController::Base does. Included before it, Rescue wraps only the action, so the " \
              "before_action's InvalidParameters escapes as a 500"
      end

      raise ArgumentError,
            "#{LABEL}: permit_params on #{name || inspect}, an ActionController::Metal controller, cannot run " \
            "this #{monitored ? 'monitor-mode' : 'enforce: true'} rule: include #{missing.join(' and ')} " \
            "before permit_params (ActionController::Rescue after AbstractController::Callbacks, as ActionController::Base does)"
    end

    # A module included later sits earlier in the ancestors and so runs
    # outside the others' process_action: Rescue is only around the
    # callbacks when it was included after them.
    def permittable_rescue_inside_callbacks?
      rescue_at = ancestors.index(::ActionController::Rescue)
      callbacks_at = ancestors.index(::AbstractController::Callbacks)
      !rescue_at.nil? && !callbacks_at.nil? && rescue_at > callbacks_at
    end

    def resolve_permit_model(model)
      case model
      when nil, false then nil
      when true then infer_permit_model
      else
        unless model.is_a?(Class) && model.respond_to?(:column_names)
          raise ArgumentError, "#{LABEL}: :model must be an ActiveRecord model class, true (infer from controller name), or nil"
        end

        model
      end
    end

    def infer_permit_model
      unless respond_to?(:controller_name)
        raise ArgumentError, "#{LABEL}: model: true needs controller_name to infer from — pass the class explicitly (model: SomeModel)"
      end

      name = controller_name.classify
      name.safe_constantize ||
        raise(ArgumentError, "#{LABEL}: model: true inferred #{name} from '#{controller_name}' but no such class exists — " \
                             "pass the class explicitly (model: SomeModel)")
    end

    # The drift guard. Nested/array fields are implicitly virtual — only
    # scalar fields, and the opaque `:json` field standing in for a
    # json/jsonb column, map one-to-one onto columns.
    #
    # A :file field is an upload, which maps to an attachment (ActiveStorage's
    # has_one_attached, Shrine) rather than a column, so it is never demanded
    # a column, as if it were virtual: true.
    def guard_contract_columns!(model_class, fields)
      checked = fields.select { |f| %i[scalar json].include?(f[:kind]) && !f[:virtual] && f[:type] != FILE_TYPE }
      return if checked.empty?

      types = checked.to_h { |f| [f[:name], f[:type]] }
      allowed = checked.select { |f| f.key?(:in) }.to_h { |f| [f[:name], f[:in]] }
      transformed = checked.select { |f| f[:transform] }.map { |f| f[:name].to_sym }
      begin
        ColumnGuard.ensure_columns_on!(LABEL, model_class, *checked.map { |f| f[:name] },
                                       types: types, check_types: Permittable.check_column_types,
                                       allowed: allowed, transformed: transformed)
      rescue ArgumentError => e
        # The type error carries its own guidance; only the missing-column one
        # needs the virtual: hint appended.
        raise e unless e.message.include?("does not exist in the database")

        raise ArgumentError, "#{e.message} If this parameter is not backed by a column, declare it with virtual: true."
      end
    end

    # `sensitive: true` on a nested or array field CASCADES to everything
    # inside it, because Rails' parameter filtering matches the leaf key it is
    # currently looking at — never the path that led there. Registering only
    # the container's own name therefore redacted nothing it promised: the
    # filter is handed ("payment", {...}), a Hash is not a String so nothing
    # is replaced, and it then recurses and asks about "card_number", which
    # was never registered.
    #
    # A sub-field opts out with an explicit `sensitive: false`. That escape
    # hatch exists because matching is a case-insensitive SUBSTRING match, so
    # cascading a generic name (:id, :name) would redact every parameter
    # app-wide that happens to contain it — occasionally a worse outcome than
    # the leak it prevents.
    # The cascade is already resolved on the field data (see
    # ContractBuilder#cascade_sensitive), so this only has to read it.
    def register_sensitive_params(fields)
      fields.each do |field|
        Permittable.register_sensitive_parameter(field[:name]) if field[:sensitive]
        register_sensitive_params(field[:fields]) if field[:fields]
      end
    end
  end

  # The contract's output: a HashWithIndifferentAccess of cast, validated,
  # defaulted values for the given action (default: the current action).
  # Absent optional fields are omitted. Raises InvalidParameters on
  # violation; raises ArgumentError when no contract covers the action
  # (that is a programmer error, not a client error).
  #
  # Memoized per action, and the memo remembers the OUTCOME rather than only
  # a success: a rejection is stored and re-raised. Validation is therefore
  # observable exactly once per action per request, which the
  # "invalid_parameters.permittable" event depends on — memoizing only
  # successes meant a rejected request that was read twice (an action calling
  # permittable_violations before permitted_params, say) instrumented twice
  # and double-counted itself in every dashboard.
  def permitted_params(action = nil)
    action = (action || permittable_action_name).to_s
    raise ArgumentError, "#{LABEL}: no action given and action_name is not set" if action.empty?

    @permittable_validated ||= {}
    outcome = @permittable_validated.fetch(action) do
      @permittable_validated[action] = permittable_outcome_for(action)
    end
    # `cause: nil` because a memoized rejection is raised from wherever the
    # action happens to read the params next — possibly inside a `rescue` of
    # something unrelated, whose exception Ruby would otherwise adopt as this
    # error's cause for good. The object and its original backtrace (the
    # first raise site, where the violation was found) are preserved.
    raise outcome, cause: nil if outcome.is_a?(InvalidParameters)

    outcome
  end

  # before_action entry point (public so hosts can `skip_before_action
  # :enforce_params_contract`). Two kinds of rule validate here: those that
  # opted in with `enforce: true`, and monitor-mode rules — monitoring must
  # not depend on the action calling permitted_params (legacy actions still
  # reading `params` directly are exactly the ones being monitored), and it
  # can never halt the request because monitor mode never raises.
  def enforce_params_contract
    action = permittable_action_name
    return nil unless action

    rule = self.class.permit_rule_for(action)
    return nil unless rule

    if permittable_mode(rule) == :monitor
      permittable_monitor_eagerly(action)
    elsif rule[:enforce]
      permitted_params(action)
    end
    nil
  end

  # Monitor mode's promise is that the action runs, whatever the request
  # holds — that is what makes it safe to turn on. Checking eagerly reads
  # `params`, which raises ActionDispatch's ParseError on a body Rails
  # cannot parse: a webhook action reading request.raw_post itself got a
  # 400 instead of running. An exception from the contract's own code
  # (validate:, transform:, finalize) became a 500 the same way. Either is
  # now logged, by class only (a parse error's message can quote the body),
  # and the action runs; one that reads permitted_params meets the same
  # exception itself, as it would with no contract at all.
  def permittable_monitor_eagerly(action)
    permitted_params(action)
  rescue StandardError => e
    return unless respond_to?(:logger) && logger

    logger.warn("#{LABEL}: [monitor] ##{action} could not be checked: #{e.class} — the action runs unchecked")
  end

  # The violation details recorded by validating `action` (default: the
  # current action) — [] when the request satisfied the contract. Triggers
  # the same memoized validation as permitted_params, so under monitor mode
  # this is the request-level observable ("what would have been
  # rejected?"); under enforce mode it swallows the raise and hands back
  # the details, which makes "would this request fail?" a one-liner in
  # tests.
  def permittable_violations(action = nil)
    action = (action || permittable_action_name).to_s
    @permittable_violations ||= {}
    unless @permittable_violations.key?(action)
      begin
        permitted_params(action)
      rescue InvalidParameters
        # validation recorded the details before raising
      end
    end
    @permittable_violations.fetch(action)
  end

  # rescue_from target — renders through the shared envelope (the host's
  # render_error when present, the identical inline shape otherwise).
  def render_invalid_parameters(error)
    ErrorEnvelope.render(
      self, message: error.message, status: error.status,
            code: "invalid_parameters", details: error.details
    )
  end

  # ParamsWrapper copies a JSON body under the controller's wrapper key
  # (`user` for UsersController) — on by default in a Rails app — and a
  # rootless contract then saw that copy as an unknown top-level key on every
  # well-formed request. Whether the copy is Rails' own has to be read before
  # ParamsWrapper#process_action wraps: afterwards `_wrapper_enabled?` answers
  # false, because params now carry the key, and nothing left in the request
  # tells Rails' copy from a client that sent `user` itself, which is exactly
  # the key the check must still flag. (Comparing the key's value with what
  # the wrapper would have built only guesses: a client can send that value.)
  #
  # So it is read here, in `process`, not in process_action. Every
  # process_action, ParamsWrapper's included, runs inside
  # AbstractController::Base#process, so no module order can put the
  # wrapping first. A process_action hook relied on Rails' own order:
  # ActionController::Base includes ParamsWrapper, so an
  # ApplicationController's Permittable runs before it. A Metal controller
  # that includes ParamsWrapper AFTER Permittable (in a subclass, say) ran
  # ParamsWrapper's process_action first, and every wrapped JSON request was
  # a 422 again.
  #
  # Public, like the method it wraps, so a caller that sends `process`
  # explicitly still can. It never becomes an action:
  # AbstractController::Base#process is a public method of every abstract
  # controller class (Metal, Base, API), and action_methods leaves those out
  # as internal. On a plain duck, which has no ParamsWrapper, the guards
  # make it a pass-through to whatever `process` the host has.
  # Assigned on every request, never only when true: a controller instance
  # dispatched twice would otherwise carry one request's exemption into the
  # next, where a `user` the client did send would pass as Rails' copy.
  def process(...)
    @permittable_wrapper_key = permittable_wrapper_copy_key
    super
  end

  private

  # The wrapper key, if ParamsWrapper is about to copy the body under it and
  # a contract on this controller would act on that; nil otherwise.
  #
  # The request is asked only when the answer can matter. A controller none
  # of whose contracts reads its input without the copy (see
  # permittable_reads_wrapper_copy?) — only rooted contracts of another name,
  # say, or the default `unknown: :ignore` with no field of the wrapper's
  # name — paid a content-type lookup and a params read on every request for
  # nothing.
  # Everything the gate reads is class-level (the wrapper's formats and name,
  # and the contracts), so a skipped probe touches nothing of the request.
  # The formats come first, in ParamsWrapper's own order: with none it never
  # wraps and never asks for its name — which it could not give, an
  # unconfigured wrapper having no controller to derive one from. The
  # contract gate is ALL of the controller's contracts, not only the one
  # covering this action: permitted_params(:create) can read another
  # action's contract from inside #update, and by then ParamsWrapper has
  # wrapped and the question can no longer be answered.
  #
  # `_wrapper_enabled?` asks the params for the key as configured. Rails'
  # params are indifferent on every supported version, so that already
  # covers `wrap_parameters :user` and "user" alike. Asking again for the
  # String keeps a client's `user` the client's on a plain string-keyed
  # params Hash too — one a test seeds into the request directly — where
  # :user would answer "not sent" and ParamsWrapper would wrap anyway.
  def permittable_wrapper_copy_key
    return unless %i[_wrapper_enabled? _wrapper_formats _wrapper_key].all? { |name| respond_to?(name, true) }
    return if _wrapper_formats.empty?

    key = _wrapper_key&.to_s
    return unless key && self.class.permittable_contracts.any? { |rule| permittable_reads_wrapper_copy?(rule, key) }
    return unless _wrapper_enabled?

    key unless request.parameters.key?(key)
  end

  # The value permitted_params memoizes: the validated params, or the
  # InvalidParameters that rejected them. ArgumentError is deliberately NOT
  # memoized — a contract that does not cover the action is a bug to fix, not
  # a verdict on this request, so it raises fresh on every call.
  def permittable_outcome_for(action)
    rule = self.class.permit_rule_for(action)
    raise ArgumentError, "#{LABEL}: no params contract declared covering ##{action}" unless rule

    validate_params_contract!(rule, action)
  rescue InvalidParameters => e
    e
  end

  def validate_params_contract!(rule, action)
    @permittable_message_memo = {} # one I18n lookup per code for this validation (see default_message_for)
    violations = []
    source = permittable_root_hash(rule, violations)
    result = ActiveSupport::HashWithIndifferentAccess.new
    if source
      checked = permittable_without_wrapper_copy(rule, source)
      result = permittable_check_hash(rule[:fields], checked, path: rule[:root] ? rule[:root].to_s : nil,
                                                              unknown: rule[:unknown], top_level: !rule[:root], violations: violations)
    end
    # finalize only sees a hash every field vouched for — never garbage.
    result = permittable_run_finalize(rule[:finalize], result, violations) if violations.empty? && rule[:finalize]
    violations.each(&:freeze)
    (@permittable_violations ||= {})[action] = violations.freeze
    return result if violations.empty?
    return permittable_monitor_pass_through(rule, source, violations) if permittable_mode(rule) == :monitor

    raise_invalid_parameters!(violations, status: source ? :unprocessable_entity : :bad_request)
  end

  # A rule's own mode: wins; otherwise the app-wide Permittable.mode.
  def permittable_mode(rule)
    rule[:mode] || Permittable.mode
  end

  # Monitor mode's violation path: emit the same instrumentation event the
  # enforce path does (payload mode: :monitor) plus a warn line, then hand
  # back what the client sent — no casts, no defaults, no transforms — but
  # only under the keys the contract declares. A violation must not unlock
  # the undeclared ones: `User.create!(permitted_params)` would assign
  # `admin` because `age` was a String. A missing root: passes an empty hash
  # (the envelope you asked for isn't there); a rootless contract also loses
  # the router's bookkeeping keys, which no contract declares.
  def permittable_monitor_pass_through(rule, source, violations)
    permittable_instrument_violations(violations, mode: :monitor)
    if respond_to?(:logger) && logger
      logger.warn("#{LABEL}: [monitor] ##{permittable_action_name} would have been rejected: " \
                  "#{permittable_violation_summary(violations)}")
    end
    return ActiveSupport::HashWithIndifferentAccess.new unless source

    permittable_monitor_filter(rule[:fields], source)
  end

  # What `params.permit` would have kept of `hash`: declared keys, recursively,
  # values as sent. Scalars are deliberately NOT copied, unlike the enforce
  # path's result: `params.permit` hands its Strings back by reference too,
  # and the values are the client's own. A field's date_select parts
  # (`on(1i)`) ride along, as permit(:on) lets them. A value whose shape does
  # not fit its declaration is dropped, as permit drops it, unless it is a
  # scalar sent to a scalar field (monitor reports the wrong type, it does
  # not hide it): a Hash or an Array of the wrong kind could carry undeclared
  # keys, e.g. into an `*_attributes` writer. Only a :json field's value, and
  # an upload, which is a scalar, stay whole.
  def permittable_monitor_filter(fields, hash)
    result = ActiveSupport::HashWithIndifferentAccess.new
    fields.each do |field|
      key = field[:name].to_s
      if hash.key?(key)
        value = permittable_monitor_value(field, hash[key])
        result[key] = value unless value.equal?(MONITOR_DROP)
      end
      count = (field[:kind] == :scalar && DATE_PARTS[field[:type]]) || 0
      (1..count).each do |position|
        part = "#{key}(#{position}i)"
        result[part] = hash[part] if hash.key?(part) && permittable_monitor_scalar?(hash[part])
      end
    end
    result
  end

  def permittable_monitor_value(field, value)
    return value if field[:kind] == :json

    fields = field[:fields]
    if fields
      if value.is_a?(Hash) && field[:kind] == :nested
        permittable_monitor_filter(fields, value)
      elsif permittable_fields_for_records?(field, value)
        value.transform_values { |record| permittable_monitor_filter(fields, record) }
      elsif value.is_a?(Array) && field[:kind] == :array
        value.grep(Hash).map { |element| permittable_monitor_filter(fields, element) }
      else
        MONITOR_DROP
      end
    elsif permittable_monitor_scalar?(value) ||
          (field[:kind] == :array && value.is_a?(Array) && value.all? { |e| permittable_monitor_scalar?(e) })
      value
    else
      MONITOR_DROP
    end
  end

  def permittable_monitor_scalar?(value)
    !value.is_a?(Hash) && !value.is_a?(Array)
  end

  def raise_invalid_parameters!(violations, status:)
    permittable_instrument_violations(violations, mode: :enforce)
    raise InvalidParameters.new("Invalid parameters: #{permittable_violation_summary(violations)}",
                                details: violations, status: status)
  end

  def permittable_instrument_violations(violations, mode:)
    ActiveSupport::Notifications.instrument(
      "invalid_parameters.permittable",
      controller: permittable_controller_name, action: permittable_action_name, details: violations, mode: mode
    )
  end

  def permittable_violation_summary(violations)
    # The param is the client-controlled part; the message (or code) is the
    # developer's, so it is handed over separately and never escaped — a
    # YAML `|` message ending in "\n" must not quote every name it follows.
    #
    # An unknown-key violation's `param:` is already reportable_text — valid
    # UTF-8, but scrubbed to U+FFFD wherever the key wasn't. That is right
    # for `details`/instrumentation (a machine reads it and only needs it not
    # to crash `to_json`), but prose can do better: permittable_prose_utf8
    # keeps a legacy byte transcodable and an invalid one visible as \xNN
    # rather than replacing it, so prose reads the RAW key when one was
    # saved (see permittable_unknown_key_violation), and falls back to the
    # param for any other violation.
    permittable_prose_list(violations) do |v|
      # The copy already names the param (`%{param} is missing`), so naming
      # it first would print it twice. Not routed through the name's
      # quoting: it is the translator's sentence, as a suffix always was.
      next ["", v[:message]] if @permittable_param_messages&.key?(v)

      name = @permittable_unknown_key_raw&.[](v) || v[:param].to_s
      [name, v[:message] ? " #{v[:message]}" : " (#{v[:code]})"]
    end
  end

  # See PROSE_LIST_LIMIT. `unknown: :error` on a request carrying 50,000
  # undeclared keys used to produce a 50,000-item sentence — a megabyte of
  # log line, or of exception message handed to every error tracker.
  # The block returns one item's name, or [name, suffix], and is called
  # only for the items actually shown — the rest are counted, never rendered.
  def permittable_prose_list(items)
    shown = items.first(PROSE_LIST_LIMIT).map { |item| permittable_prose_item(*yield(item)) }.join(", ")
    return shown if items.length <= PROSE_LIST_LIMIT

    "#{shown}, and #{items.length - PROSE_LIST_LIMIT} more"
  end

  # See PROSE_ITEM_LIMIT, PROSE_UNSAFE and PROSE_AMBIGUOUS. The item is the
  # name plus the suffix, truncated as one. Only a name that needs it is
  # quoted and escaped, judged by the part of it the truncated item would
  # SHOW — a control character past the cut is not printed, so it quotes
  # nothing. Every ordinary name therefore prints exactly as before, just
  # always as UTF-8: a Windows-1252 or binary key is converted rather than
  # written raw, and names of mixed encodings can be joined.
  def permittable_prose_item(name, suffix = "")
    text = permittable_prose_utf8(name[0, PROSE_SCAN_LIMIT])
    suffix = permittable_prose_utf8(suffix)
    more = !name[PROSE_SCAN_LIMIT].nil?
    fits = !more && text.length + suffix.length <= PROSE_ITEM_LIMIT
    shown = fits ? text : text[0, PROSE_ITEM_LIMIT - 3]
    if !shown.valid_encoding? || shown.match?(PROSE_UNSAFE) || shown.match?(PROSE_AMBIGUOUS)
      return permittable_prose_quoted(text, more, suffix)
    end

    fits ? "#{text}#{suffix}" : "#{"#{text}#{suffix}"[0, PROSE_ITEM_LIMIT - 3]}..."
  end

  # The name is truncated by whole escapes, never through one: cutting the
  # escaped text at a fixed width could print a dangling backslash, or half
  # of an escape. When the name itself is cut, the "..." goes outside the
  # closing quote, so the quotes still delimit exactly what is shown. A
  # quoted name that fits the limit on its own is never cut: the suffix is
  # cut instead, to whatever room is left — possibly none — and the "..."
  # that marks it may then run up to three characters past the limit. A
  # dropped developer suffix is better flagged than hidden, and the name is
  # the part a reader is there for. Only as many characters are escaped as
  # can be shown.
  def permittable_prose_quoted(text, more, suffix)
    budget = PROSE_ITEM_LIMIT - 2 # the two quotes
    pieces = []
    length = 0
    text.each_char do |char|
      pieces << permittable_prose_escape(char)
      length += pieces.last.length
      break if length > budget
    end
    if !more && length <= budget
      quoted = "\"#{pieces.join}\""
      return "#{quoted}#{suffix}" if quoted.length + suffix.length <= PROSE_ITEM_LIMIT

      return "#{quoted}#{suffix[0, [PROSE_ITEM_LIMIT - 3 - quoted.length, 0].max]}..."
    end

    length -= pieces.pop.length while length > budget - 3
    "\"#{pieces.join}\"..."
  end

  # A byte that is not valid UTF-8 is shown as \xNN rather than passed
  # through: it is not a character a person can read, and a lone 0x85 or
  # 0x9B is NEL or CSI to a Latin-1 terminal. A character beyond the BMP
  # (the Cf tag characters) is \u{XXXXX}, since \uXXXX holds only four digits.
  def permittable_prose_escape(char)
    return char.bytes.map { |byte| format('\x%02X', byte) }.join unless char.valid_encoding?

    PROSE_ESCAPES.fetch(char) do
      next char unless char.match?(PROSE_UNSAFE)

      char.ord > 0xFFFF ? format('\u{%X}', char.ord) : format('\u%04X', char.ord)
    end
  end

  # PROSE_UNSAFE is a UTF-8 pattern, and matching it against a binary key
  # with high bytes raises Encoding::CompatibilityError — a log line must
  # never be what fails a request. A binary key has no charset to convert
  # from, and Rack hands UTF-8 bytes over as binary, so it is read as UTF-8.
  # A key in a real encoding is transcoded character by character: what
  # maps is converted, and only a byte that does not (Windows-1252 leaves
  # 0x81, 0x8D, 0x8F, 0x90 and 0x9D undefined) is kept as an invalid byte,
  # which the escaper then shows as \xNN — rather than reading the whole
  # key as UTF-8, which turned a mappable é into \xE9 and mojibake into
  # characters the client never sent.
  def permittable_prose_utf8(item)
    return item if item.encoding == Encoding::UTF_8
    return item.dup.force_encoding(Encoding::UTF_8) if item.encoding == Encoding::BINARY || item.ascii_only?

    converter = Encoding::Converter.new(item.encoding, Encoding::UTF_8)
    source = item.dup
    out = String.new(encoding: Encoding::UTF_8)
    out << converter.primitive_errinfo[3].force_encoding(Encoding::UTF_8) until converter.primitive_convert(source, out) == :finished
    out
  rescue EncodingError # no converter, as for a dummy encoding such as UTF-7
    item.dup.force_encoding(Encoding::UTF_8)
  end

  # One violation detail entry. A field's `message:` (String, or Hash keyed
  # by code) attaches a human-readable message; entries without one keep
  # the bare { param:, code: } shape, so existing consumers see no change.
  def permittable_violation(field, param, code)
    entry = { param: param, code: code.to_s }
    message, names_param = permittable_message_for(field, code, param)
    entry[:message] = message if message
    permittable_param_messages[entry] = true if names_param
    entry
  end

  # The violations whose message spells the param itself, by identity.
  def permittable_param_messages
    @permittable_param_messages ||= {}.compare_by_identity
  end

  # Resolution order: the field's own `message:` (String, or Hash entry for
  # this code), then the app's I18n copy (permittable.errors.<code>), then
  # nothing — the bare { param:, code: } shape.
  def permittable_message_for(field, code, param)
    spec = field[:message]
    return [spec, false] if spec.is_a?(String)

    own = spec && spec[code.to_sym]
    return [own, false] if own

    Permittable.default_message_and_param_use(code, param: param, memo: @permittable_message_memo)
  end

  def permittable_run_finalize(finalizer, result, violations)
    runner = FinalizeRunner.new(violations, permittable_param_messages)
    finalized = catch(:permittable_finalize_halt) do
      runner.instance_exec(result, &finalizer)
    end
    return result unless violations.empty?
    unless finalized.is_a?(Hash)
      raise ArgumentError,
            "#{LABEL}: finalize must return the params Hash (got #{finalized.class}) — " \
            "end the block with the hash, e.g. `p` or `p.except(:scaffolding)`"
    end

    finalized.is_a?(ActiveSupport::HashWithIndifferentAccess) ? finalized : ActiveSupport::HashWithIndifferentAccess.new(finalized)
  end

  def permittable_root_hash(rule, violations)
    raw = permittable_plain_params
    unless rule[:root]
      return raw unless permittable_non_object_body?(rule, raw)

      violations << permittable_violation({}, NON_OBJECT_BODY, "invalid_type")
      return nil
    end

    key = rule[:root].to_s
    value = raw[key]
    # ParamsWrapper copies a non-object body under its key too (`user: {}`
    # with a model, `user: {_json: ..}` without), which would pass as the
    # client's envelope. The client sent no root, so it is missing. Judged
    # by the body's own keys: a query string or path parameter beside `_json`
    # is no object body either. A root block declaring `_json` reads it on
    # purpose, as a rootless contract's declared `_json` does.
    value = nil if key == @permittable_wrapper_key && rule[:fields].none? { |f| f[:name].to_s == "_json" } &&
                   permittable_json_scalar_body?(raw, request.request_parameters.keys - [key])
    return value if value.is_a?(Hash)

    # A root that is absent and a root sent with the wrong shape
    # ({"user": "bob"}) are different client mistakes, and telling a client
    # that the key it just sent is "missing" sends it looking in the wrong
    # place. Absence is the gem's own definition of it, so `{"user": ""}`
    # still reads as missing. Either way the envelope is malformed, so both
    # remain a 400.
    #
    # No field declares the root, so message resolution can only come from
    # I18n ({} has no :message).
    code = permittable_absent?(value, raw, key) ? "missing" : "invalid_type"
    violations << permittable_violation({}, key, code)
    nil
  end

  # Rails parks a JSON body that is not an object (`[1]`, `5`, `"x"`) under
  # `_json`, a key no client wrote. Under `unknown: :error` it was reported
  # as an "unknown" `_json`; the body is malformed, as a rooted contract's
  # non-object body is (a 400). Only where `_json` was already refused: an
  # `unknown: :ignore` action may still read `params[:_json]` itself, and a
  # contract that declares `_json` has asked for it. A request only — a
  # standalone Contract has no body — and a JSON one: `_json` in a form is
  # just an unknown field. An object body that happens to use the name is
  # not that: Rails never wraps one, so `_json` must be the only key the
  # client sent (the router's, the path's and ParamsWrapper's keys are not
  # the client's) and not itself a Hash.
  def permittable_non_object_body?(rule, raw)
    rule[:unknown] == :error && rule[:fields].none? { |f| f[:name].to_s == "_json" } &&
      permittable_json_scalar_body?(raw, raw.keys - UNCHECKED_TOP_LEVEL_KEYS - permittable_request_supplied_keys -
                                         [@permittable_wrapper_key, permittable_configured_csrf_key])
  end

  def permittable_json_scalar_body?(raw, sent)
    sent == ["_json"] && !raw["_json"].is_a?(Hash) &&
      respond_to?(:request) && request.respond_to?(:content_mime_type) &&
      request.content_mime_type&.symbol == :json
  end

  # One plain HashWithIndifferentAccess view of `params`, whatever the
  # stack: ActionController::Parameters (to_unsafe_h — this concern does
  # its own permitting, that is the point) or a plain hash in tests.
  def permittable_plain_params
    raw = params
    raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
    ActiveSupport::HashWithIndifferentAccess.new(raw)
  end

  def permittable_check_hash(fields, hash, path:, unknown:, top_level:, violations:)
    result = ActiveSupport::HashWithIndifferentAccess.new
    hash = permittable_read_date_parts(fields, hash)
    fields.each do |field|
      key = field[:name].to_s
      full = permittable_path(path, key)
      value = permittable_normalized(field, hash[key])

      if permittable_absent?(value, hash, key)
        if permittable_explicit_null?(field, hash, key)
          result[key] = nil
        elsif field.key?(:default)
          result[key] = permittable_default(field)
        elsif field[:required]
          violations << permittable_violation(field, full, "missing")
        end
        next
      end

      permittable_check_field(field, value, full, result, unknown: unknown, violations: violations)
    end
    permittable_check_unknown(fields, hash, path: path, unknown: unknown, top_level: top_level, violations: violations)
    result
  end

  # See DATE_PARTS. A :date or :datetime field reads the parts sent for it
  # as its own value. They are replaced, in a COPY of `hash`, by the one
  # value they make, under the field's own key, so the walk sees exactly
  # what it would have had the client sent that value: the cast, `in:`,
  # `validate:`, `transform:`, the absence rule and `nullable:` all apply
  # unchanged, the action gets the field's own key, and the unknown-keys
  # check never sees the parts it read. `hash` itself is left as it is: it
  # may be the request's own params, which monitor mode hands back as they
  # arrived.
  #
  # Only when the field's own key is ABSENT. When both are sent, the key the
  # contract declares wins the VALUE, and the parts are left in the copy,
  # untouched, for the unknown-keys check to judge as it always has: flagged
  # under `unknown: :error`, logged under `:log`, dropped under `:ignore`.
  # They must not be consumed unread: strong parameters passes them through
  # `permit(:starts_on)` (the legacy action of an `enforce: true` rollout) and
  # ActiveRecord assigns multiparameter attributes AFTER the plain ones, so
  # parts hidden from `unknown: :error` would overwrite the value the
  # contract validated. And not when the contract declares one of the parts
  # as a field of its own, which is how a contract could carry them through
  # before this: that field keeps it.
  def permittable_read_date_parts(fields, hash)
    read = nil
    fields.each do |field|
      count = field[:kind] == :scalar && DATE_PARTS[field[:type]]
      next unless count

      key = field[:name].to_s
      names = Array.new(count) { |index| "#{key}(#{index + 1}i)" }
      next if hash.key?(key)
      next unless names.any? { |name| hash.key?(name) }
      next if fields.any? { |other| names.include?(other[:name].to_s) }

      read ||= hash.dup
      parts = {}
      names.each.with_index(1) { |name, position| parts[position] = read.delete(name) if read.key?(name) }

      # Parts that make no value are handed to the field as the several
      # values they are, which a scalar refuses as invalid_type: on the
      # field's own path, with its own message:, as for `?starts_on[]=x`.
      read[key] = permittable_date_from_parts(parts, field[:type]) || parts.values
    end
    read || hash
  end

  # The ISO 8601 String that `parts` (keyed by Rails' positions, 1-3 the
  # date and 4-6 the time) spell for a field of `type`, "" when they spell
  # the field sent empty, or nil when they spell nothing at all. A String is
  # what a :date or :datetime field already reads, so its cast and that
  # cast's rules (a zoneless datetime is UTC) stay in one place.
  #
  # This follows ActiveRecord's own reading of the same parts
  # (ActiveModel::Type::Date and DateTime cast them as a Hash): a value
  # needs all of (1i)-(3i), and when any one of them is blank the attribute
  # is nil, so the field reads as sent empty. That has to be ANY and not all
  # of them: Rails fills a part it discards (discard_day, or the date of a
  # time_select) through a hidden input, and the year and month selects of
  # an untouched picker still sit on their prompts beside it, so the form
  # arrives as {"(1i)" => "", "(2i)" => "", "(3i)" => "1"}. The time parts
  # of a :datetime are the other way round: ActiveModel defaults a blank
  # (4i), (5i) or (6i) to 00 once the date is there, and so does this. The
  # blank part need only be among those SENT: ActiveModel reads a Hash with
  # (2i) and (3i) but no (1i), or with (1i) and (2i) but no (3i), as nil when
  # one of the ones it has is blank, and so does this. A part that is missing
  # with no blank sibling is nil here, for a scalar to refuse as
  # invalid_type, when it is one of (1i)-(3i): a time_select with
  # `ignore_date:` sends only (4i) and (5i), and a :datetime needs a date.
  # A MISSING (4i), (5i) or (6i) is 00 like a blank one, which is what
  # ActiveModel does with {1 => 2026, 2 => 10, 3 => 17}: a date_select on a
  # :datetime column, or a datetime_select with `discard_hour:`, sends the
  # date alone, and (6i) comes with `include_seconds:` only.
  # Whatever else is not an unsigned decimal integer is nil likewise.
  def permittable_date_from_parts(parts, type)
    return "" if (1..3).any? { |position| parts.key?(position) && Coercion.absent_value?(parts[position]) }

    time = type == :datetime
    digits = (1..3).map { |position| permittable_date_part(parts[position], year: position == 1) }
    if time
      # A time part that is blank or missing is 00, as ActiveModel reads it.
      digits += (4..6).map do |position|
        next "00" if !parts.key?(position) || Coercion.absent_value?(parts[position])

        permittable_date_part(parts[position])
      end
    end
    return nil if digits.include?(nil)

    year, month, day, hour, minute, second = digits
    time ? "#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}" : "#{year}-#{month}-#{day}"
  end

  # One part's digits, padded once its leading zeros are dropped: "7" and
  # "007" are both "07". Joined as sent, Date._parse reads "2026-007-5" as
  # May 7th. The year is padded to four digits, so "99" is the year 99 (as
  # ActiveRecord reads it) rather than a two-digit year Date._parse places
  # in 1999, and is otherwise left to the cast, as a year in a String is.
  # Any other part has at most two digits: a month of "100" is no value a
  # select offers, and Date._parse would read the string around it some
  # other way. A non-negative Integer is the digits it prints: a JSON body or
  # an `as: :json` request cannot send the String a form does, and
  # ActiveRecord reads either. nil for anything that is not an unsigned
  # decimal integer.
  def permittable_date_part(part, year: false)
    part = part.to_s if part.is_a?(Integer) && !part.negative?
    text = Coercion.utf8_text(part) if part.is_a?(String)
    return nil unless text&.match?(DATE_PART_FORMAT)

    digits = text.sub(/\A0+(?=\d)/, "")
    return digits.rjust(4, "0") if year

    digits.rjust(2, "0") if digits.length <= 2
  end

  def permittable_check_field(field, value, full, result, unknown:, violations:)
    key = field[:name].to_s
    case field[:kind]
    when :scalar
      # Already normalized by permittable_normalized, before the absence rule.
      permittable_check_whole(field, permittable_check_scalar(field, value), full, result, violations: violations)
    when :json
      permittable_check_whole(field, permittable_check_json(field, value), full, result, violations: violations)
    when :nested
      if value.is_a?(Hash)
        result[key] = permittable_check_hash(field[:fields], ActiveSupport::HashWithIndifferentAccess.new(value),
                                             path: full, unknown: unknown, top_level: false, violations: violations)
      else
        violations << permittable_violation(field, full, "invalid_type")
      end
    when :array
      value = value.values if permittable_fields_for_records?(field, value)
      if value.is_a?(Array)
        result[key] = permittable_check_array(field, value, path: full, unknown: unknown, violations: violations)
      else
        violations << permittable_violation(field, full, "invalid_type")
      end
    end
  end

  # Whether `value` is an array of hashes sent the way Rails' fields_for
  # sends one: `user[addresses_attributes][0][city]` reaches the params as a
  # Hash keyed "0", "1", ... (or a timestamp, for a record added in the
  # browser). Strong params permits exactly this shape (its
  # fields_for_style?: every key an integer, every value a hash) and
  # accepts_nested_attributes_for reads its values in order, so an
  # `array ... do` field reads them as its elements. Paths then count the
  # records in the order sent. An empty Hash is that shape with no records (as
  # strong params permits it) and reads as []; a Hash of scalars is not this
  # shape and stays invalid_type.
  def permittable_fields_for_records?(field, value)
    field[:fields] && value.is_a?(Hash) &&
      value.all? { |key, record| key.to_s.match?(/\A-?\d+\z/) && record.is_a?(Hash) }
  end

  # The bounds, then `validate:`, with the copy the result needs made in the
  # middle. The opaque hash is handed over whole, and HashWithIndifferentAccess
  # rebuilt its containers but not the Strings inside them, so it is
  # deep-copied for the reason permittable_normalized copies a String — but
  # only once it is within its bounds. Copying first meant a megabyte
  # payload refused on `length:` or `max_depth:` was copied in full just to
  # be refused, undoing the early exit those bounds exist for.
  def permittable_check_json(field, value)
    status, code = Coercion.check_json_bounds(field, value)
    return [status, code] unless status == :ok

    # Not deep_dup, which recurses (see DeepCopy).
    Coercion.check_custom(field[:validate], DeepCopy.call(value, dup_leaves: true))
  end

  # The shared tail of the two kinds whose entire value is checked in one
  # call — a scalar, or an opaque hash. A clean value is transformed into the
  # result; anything else records its code.
  def permittable_check_whole(field, outcome, full, result, violations:)
    status, out = outcome
    if status == :ok
      result[field[:name].to_s] = permittable_transform(field, out)
    else
      violations << permittable_violation(field, full, out)
    end
  end

  def permittable_check_array(field, value, path:, unknown:, violations:)
    # A scalar array's "" elements are absent, as "" is for a field: the
    # hidden `name="post[tag_ids][]" value=""` that collection_check_boxes
    # and `select multiple: true` render, so that unchecking every box still
    # sends the key, made every submit a 422 for `of: :integer`. Each kept
    # element keeps the index the client sent it at, so violation paths
    # still point into the request. A null element, which no form sends,
    # is still refused.
    blank = ->(element) { !field[:fields] && element.is_a?(String) && element.empty? }
    count = field[:fields] ? value.length : value.length - value.count(&blank)

    # `length:` is a BOUND, not a report. An array outside it is rejected
    # whatever its contents, so checking those contents can only add work and
    # noise: a 200k-element payload against `length: 0..10` used to cast every
    # element, collect 200k more violations, and answer with a multi-megabyte
    # 422 — for a request already refused by its first check. Stopping here
    # keeps the cost of an oversized array proportional to rejecting it (the
    # blank count above allocates nothing).
    if field[:length] && !Coercion.length_ok?(field[:length], count)
      violations << permittable_violation(field, path, "length")
      return nil
    end

    before = violations.length
    elements = value.each_with_index.reject { |element, _| blank.call(element) }
    out = elements.map do |element, index|
      permittable_check_element(field, element, "#{path}[#{index}]", unknown: unknown, violations: violations)
    end
    # validate: and transform: see only a fully-valid array. A partially-nil
    # one (element violations) would hand user code garbage it never agreed
    # to see — and for validate: that was a crash, not just garbage:
    # `validate: ->(a) { a.sum < 100 }` sent `["x", 2]` raised TypeError on
    # the nil where "x" failed to cast, turning the element's 422 into a 500.
    #
    # The cost is real and accepted: the whole-array verdict is no longer
    # reported ALONGSIDE element violations. `[1, "x", 1]` against a
    # uniqueness validator reports only `ids[1]`; the client fixes it,
    # resends, and only then learns of the duplicate. Running app code over
    # nils it never agreed to handle is the worse failure.
    #
    # An undeclared key inside an element (`unknown: :error`) is not such a
    # violation: it removes nothing from the element validate: sees, so it
    # does not stop validate: from running.
    #
    # transform: is stricter, as on the scalar path: it runs only when
    # NOTHING violated, validate: included — a transform may rely on what
    # validate: checked (`Math.sqrt` after "all positive").
    elements_valid = violations.drop(before).all? { |v| permittable_unknown_key_violation?(v) }
    validator = permittable_array_validator(field)
    if validator && elements_valid
      status, code = Coercion.check_custom(validator, out)
      violations << permittable_violation(field, path, code) unless status == :ok
    end
    # Transform only a fully-valid array — a partially-nil one (element
    # violations) would hand user code garbage it never agreed to see.
    violations.length == before ? permittable_transform(field, out) : out
  end

  # The one place a field's `transform:` is applied — a seam, so that
  # AuthoredValues can walk an authored default through this same walker
  # without running app code over it at class load.
  def permittable_transform(field, value)
    field[:transform] ? field[:transform].call(value) : value
  end

  # More seams, for the same reader: how a scalar field's value, and an
  # array element, are cast. A request's are cast as they come; an authored
  # default: or example: is also held to the nine digits the export prints.
  def permittable_check_scalar(field, value)
    Coercion.check_scalar(field, value)
  end

  def permittable_cast_element(field, element)
    Coercion.cast(field[:of], element)
  end

  # A third seam, for the same reader: the array-level `validate:` to run.
  def permittable_array_validator(field)
    field[:validate]
  end

  def permittable_check_element(field, element, path, unknown:, violations:)
    if field[:fields]
      unless element.is_a?(Hash)
        violations << permittable_violation(field, path, "invalid_type")
        return nil
      end
      return permittable_check_hash(field[:fields], ActiveSupport::HashWithIndifferentAccess.new(element),
                                    path: path, unknown: unknown, top_level: false, violations: violations)
    end

    status, out = permittable_cast_element(field, permittable_own(element))
    return out if status == :ok

    violations << permittable_violation(field, path, out)
    nil
  end

  # `normalize:` runs BEFORE the absence rule, not inside the cast, so there
  # stays exactly ONE reading of absence. Otherwise a value that normalizes to
  # empty walked straight past it: `required :name, :string, normalize:
  # :squish` rejected "" as missing but accepted "   " as "" — the silent
  # corruption strict coercion exists to refuse, delivered by the gem's own
  # preset. Only scalars take normalize:, and apply_normalize is itself a
  # no-op without one, so it owns that decision for every caller.
  #
  # It is also where a request's String stops being the request's. Nothing
  # the walker hands to app code — `normalize:`, `validate:`, `transform:`,
  # the result — may alias the caller's params, or `permitted_params[:name]
  # << "x"` (or `normalize: ->(v) { v.strip! || v }`) rewrites the caller's
  # Hash or ActionController::Parameters behind the app's back. Copying at
  # the walker's input, ahead of normalize:, makes it one copy per String;
  # String#dup shares a long String's buffer copy-on-write, so the copy is
  # cheap until someone writes to it. `of:` elements get the same treatment
  # in permittable_check_element, and a :json hash in permittable_check_json.
  def permittable_normalized(field, value)
    Coercion.apply_normalize(field[:normalize], permittable_own(value))
  end

  def permittable_own(value)
    value.is_a?(String) ? value.dup : value
  end

  # An authored default belongs to the contract, which is frozen data (see
  # ContractBuilder#freeze_authored), so every request gets a deep copy of it.
  # Copying only a top-level String was not enough: HashWithIndifferentAccess
  # copies a frozen Array or Hash as it assigns it, but not what is INSIDE
  # one, so `permitted_params[:tags].first << "x"` on an `of: :string`
  # default — or any edit to a String in a :json default — raised
  # FrozenError. A deep copy leaves every value in the result the app's own
  # to mutate.
  def permittable_default(field)
    field[:default].deep_dup
  end

  # nil and "" are both ABSENT — see the module comment.
  def permittable_absent?(value, hash, key)
    !hash.key?(key) || Coercion.absent_value?(value)
  end

  # `nullable: true` splits the one absence rule in two: a key the client
  # never sent is still absent (defaults apply, required violates), but a key
  # sent EMPTY is an explicit null — the field yields nil, so a PATCH can
  # clear a column. Nothing is cast or checked: there is no value to check,
  # and `transform:` never sees a nil it did not agree to.
  def permittable_explicit_null?(field, hash, key)
    field[:nullable] && hash.key?(key)
  end

  def permittable_check_unknown(fields, hash, path:, unknown:, top_level:, violations:)
    return if unknown == :ignore

    declared = fields.map { |f| f[:name].to_s }
    extra = hash.keys.map(&:to_s) - declared
    if top_level
      extra -= UNCHECKED_TOP_LEVEL_KEYS + permittable_request_supplied_keys
      extra -= [permittable_configured_csrf_key].compact
      extra -= permittable_image_submit_keys(hash, extra)
    end
    return if extra.empty?

    if unknown == :error
      extra.each { |key| violations << permittable_unknown_key_violation(path, key) }
    elsif respond_to?(:logger) && logger
      listed = permittable_prose_list(extra) { |key| permittable_path(path, permittable_prose_utf8(key)) }
      logger.warn("#{LABEL}: unknown parameter(s) ignored by the ##{permittable_action_name} contract: #{listed}")
    end
  end

  # The top-level keys THIS request's router put into params, beyond the
  # fixed UNCHECKED_TOP_LEVEL_KEYS: whatever it matched out of the URL
  # (`PATCH /users/1` merges `id`, which the exported OpenAPI documents as a
  # path parameter, not a body field). A controller only — a plain params
  # duck and a standalone Contract have no request, so they exempt nothing
  # extra. Subtracted from the undeclared keys, so a contract that DECLARES
  # `id` still has that field checked like any other: the value is real, the
  # URL carried it.
  def permittable_request_supplied_keys
    return [] unless respond_to?(:request) && request.respond_to?(:path_parameters)

    request.path_parameters.keys.map(&:to_s)
  end

  # The click point of an image submit among `keys` (the undeclared top-level
  # keys). image_submit_tag renders <input type="image">, and a browser
  # submitting through it posts where it was clicked: `x=12&y=7`, or
  # `save.x=12&save.y=7` when the tag is named "save" (Rack keeps a dotted
  # key as it is). Like the other FORM_KEYS these are the framework's own
  # keys, so `unknown: :error` must not fail the form for them. Unlike them
  # `x` and `y` are ordinary names a contract may really be sent, so a
  # lone `x` is still flagged: a point is exempt only as a PAIR, both of
  # them in `keys` (a declared `x` or `y` is not, and is checked as a field)
  # and both digits, which is all a browser sends (coordinates are never
  # negative or fractional). Read by bytes, since a client's key or value can
  # be invalid UTF-8, which a regexp refuses to match, or another encoding
  # altogether (a UTF-16 key makes `end_with?` raise).
  def permittable_image_submit_keys(hash, keys)
    by_bytes = keys.to_h { |key| [key.b, key] }
    by_bytes.each_with_object([]) do |(bytes, key), point|
      next unless bytes == "x" || bytes.end_with?(".x")

      partner = by_bytes["#{bytes.delete_suffix('x')}y"]
      point.push(key, partner) if partner && [key, partner].all? { |name| permittable_digits?(hash[name]) }
    end
  end

  def permittable_digits?(value)
    value.is_a?(String) && !value.empty? && value.each_byte.all? { |byte| byte.between?(48, 57) }
  end

  # FORM_KEYS bakes in "authenticity_token" — Rails' DEFAULT CSRF parameter
  # name — but `config.action_controller.request_forgery_protection_token`
  # lets an app rename it, and an app that does trips `unknown: :error` on
  # every ordinary form submission: exactly the bug FORM_KEYS exists to
  # prevent, just spelled with the app's own key instead of the default one.
  # The configured name isn't knowable at class-load time (it can vary per
  # controller, and Rails may not have finished initializing yet), so it's
  # read fresh here off the live controller instead of folded into a frozen
  # constant. `request_forgery_protection_token` comes from
  # ActionController::RequestForgeryProtection, included by ActionController
  # ::Base; a plain params duck or a standalone Contract has no such method
  # and exempts nothing beyond FORM_KEYS's own "authenticity_token".
  def permittable_configured_csrf_key
    return nil unless respond_to?(:request_forgery_protection_token)

    token = request_forgery_protection_token
    token && token.to_s
  end

  # A contract's input without ParamsWrapper's copy of the body, when Rails
  # made one (see process) and the contract reads its input without it (see
  # permittable_drops_wrapper_copy?). Removed rather than merely exempted
  # from the unknown-keys check, because the client never sent that key: a
  # contract that happens to declare a scalar or array field of the
  # wrapper's name (`optional :feedback, :string` on FeedbackController)
  # would otherwise validate Rails' copy of the whole body as that field — a
  # false 422 invalid_type for a well-formed request. Top level only, where
  # the copy lives. Only what is checked changes: monitor mode's
  # pass-through never carries the copy, which no contract declared.
  def permittable_without_wrapper_copy(rule, source)
    key = @permittable_wrapper_key
    key && permittable_drops_wrapper_copy?(rule, key) ? source.except(key) : source
  end

  # Whether the probe's answer matters to `rule`: it drops the copy, or its
  # root is the copy's key and a non-object body must not pass as that root.
  def permittable_reads_wrapper_copy?(rule, key)
    rule[:root] ? rule[:root].to_s == key : permittable_drops_wrapper_copy?(rule, key)
  end

  # Whether `rule` reads its input without ParamsWrapper's copy under `key`
  # — and so whether the probe's answer changes anything for it, which is
  # why permittable_wrapper_copy_key asks this too before touching the
  # request. Not for a rooted contract: it reads the copy as its root, which
  # is exactly what ParamsWrapper is for (a non-object body's copy is not a
  # root: see permittable_root_hash). Not for a rootless one declaring
  # `key` as a hash container (a nested block or :json) either: that
  # contract is reading the copy ON PURPOSE, a root: spelled as a field, and
  # it worked that way before the copy was ever dropped — dropping it would
  # turn every such request into `user missing`. Any other field of that
  # name would validate the copy, so the copy goes whatever the unknown:
  # mode. Undeclared, it would only be flagged as unknown, which
  # `unknown: :ignore` never does, so there the copy changes nothing.
  def permittable_drops_wrapper_copy?(rule, key)
    return false if rule[:root]

    field = rule[:fields].find { |f| f[:name].to_s == key }
    field ? !WRAPPER_CONTAINER_KINDS.include?(field[:kind]) : rule[:unknown] != :ignore
  end

  def permittable_path(path, key)
    path ? "#{path}.#{key}" : key
  end

  # The one place a CLIENT's key enters a path, so the only one converted to
  # reportable UTF-8 (see Coercion.reportable_text) — every declared key a
  # request walks through is the contract's own name and is left alone.
  #
  # The entry is also remembered by identity, which is how
  # permittable_check_array tells an undeclared key from a sub-field that
  # failed. The code alone cannot: a sub-field's validate: may itself
  # return :unknown.
  def permittable_unknown_key_violation(path, key)
    entry = permittable_violation({}, permittable_path(path, Coercion.reportable_text(key)), "unknown")
    (@permittable_unknown_key_violations ||= {}.compare_by_identity)[entry] = true
    # Prose (the exception message) gets the richer transcoding instead of
    # `param:`'s scrubbed-to-U+FFFD text — see permittable_violation_summary.
    # permittable_prose_utf8, not Coercion.reportable_text, is what keeps the
    # concatenation with `path` (the contract's own UTF-8 field names) from
    # raising Encoding::CompatibilityError, the same as the :log line below.
    (@permittable_unknown_key_raw ||= {}.compare_by_identity)[entry] = permittable_path(path, permittable_prose_utf8(key))
    entry
  end

  def permittable_unknown_key_violation?(entry)
    @permittable_unknown_key_violations&.key?(entry) || false
  end

  def permittable_action_name
    respond_to?(:action_name) && action_name ? action_name.to_s : nil
  end

  def permittable_controller_name
    return controller_path if respond_to?(:controller_path)

    self.class.name
  end
end

# Class-load reading of an authored array default:/example: — the request
# walker itself, so it needs the concern's body loaded.
require "permittable/authored_values"

# Contract exporters — the other readers of the frozen contract registry.
# Loaded after the module body so OpenAPI can see the concern's own methods.
require "permittable/json_schema"
require "permittable/open_api"

# Contract WRITER — drafts permit_params blocks from a model's columns and
# existing params.permit calls (the permittable:generate rake task).
require "permittable/generator"

# Standalone contracts — the same DSL callable on any Hash, no controller.
require "permittable/contract"

# Contract COVERAGE — the registry crossed with the route set, so a
# half-covered controller is as visible as an uncovered one.
require "permittable/audit"

# Reusable field lists — `Permittable.fields` + the builder's `use` verb.
require "permittable/field_group"

# Boot-time integration (filter_parameters registration, the
# permittable:openapi rake task), Rails apps only
require "permittable/railtie" if defined?(Rails::Railtie)
