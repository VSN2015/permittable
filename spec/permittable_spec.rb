require "open3"

RSpec.describe Permittable do
  # FakeController responds to neither before_action nor rescue_from, so the
  # concern's guarded included-block installs nothing — specs drive
  # #permitted_params / #enforce_params_contract directly.
  def permittable_class(&declaration)
    Class.new(FakeController) do
      include Permittable

      class_eval(&declaration) if declaration
    end
  end

  def controller(klass, params: {}, action: "create")
    c = klass.new(params: params)
    c.define_singleton_method(:action_name) { action }
    c
  end

  # Build + validate in one step for the common case.
  def permit(params, action: "create", &declaration)
    controller(permittable_class(&declaration), params: params, action: action).permitted_params
  end

  # FakeController wraps a Hash in HashWithIndifferentAccess; this hands the
  # concern a real ActionController::Parameters instead, as Rails would.
  def permit_parameters(parameters, &declaration)
    c = controller(permittable_class(&declaration))
    c.params = parameters
    c.permitted_params
  end

  def violations_for(params, action: "create", &declaration)
    permit(params, action: action, &declaration)
    raise "expected InvalidParameters"
  rescue described_class::InvalidParameters => e
    e
  end

  after { Permittable.filter_parameter_registry.reset! }

  # Shared by the observability and monitor-mode blocks.
  def recording_notifications
    events = []
    subscription = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
      events << payload
    end
    begin
      yield
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end
    events
  end

  describe "macro validation" do
    it "requires a block" do
      expect { permittable_class { permit_params :create } }
        .to raise_error(ArgumentError, /requires a block/)
    end

    it "rejects an empty contract" do
      expect { permittable_class { permit_params(:create) {} } }
        .to raise_error(ArgumentError, /at least one field/)
    end

    it "rejects an unknown :unknown mode" do
      expect { permittable_class { permit_params(:create, unknown: :explode) { required :a } } }
        .to raise_error(ArgumentError, /:unknown must be one of ignore, log, error/)
    end

    it "rejects a non-Symbol root, pointing at the rootless recipe for several envelopes" do
      expect { permittable_class { permit_params(:create, root: %i[user address_attributes]) { required :a } } }
        .to raise_error(ArgumentError, /:root must be one key.*rootless contract with one nested block per key/)
    end

    it "rejects an unknown field option, naming the allowed ones" do
      expect { permittable_class { permit_params(:create) { required :a, :string, minimum: 3 } } }
        .to raise_error(ArgumentError, /unknown option\(s\) :minimum for field :a.*allowed:/)
    end

    it "rejects an unknown type" do
      expect { permittable_class { permit_params(:create) { required :a, :money } } }
        .to raise_error(ArgumentError, /unknown type :money.*supported: string, integer/)
    end

    it "names json among the supported types of an unknown field type, but not for an array's of:" do
      expect { permittable_class { permit_params(:create) { optional :t, :time } } }
        .to raise_error(ArgumentError, /unknown type :time.*supported: .*file, json\)/)
      expect { permittable_class { permit_params(:create) { array :t, of: :time } } }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include("json") }
    end

    it "rejects required + default (default implies optional)" do
      expect { permittable_class { permit_params(:create) { required :a, :string, default: "x" } } }
        .to raise_error(ArgumentError, /required and cannot have a :default/)
    end

    it "rejects required + default on an array field, the same way" do
      expect { permittable_class { permit_params(:create) { array :tags, of: :string, required: true, default: ["x"] } } }
        .to raise_error(ArgumentError, /required and cannot have a :default/)
    end

    it "rejects format/length/normalize on non-string fields" do
      %i[format length normalize].zip([/\d/, 1..3, :squish]).each do |opt, value|
        expect { permittable_class { permit_params(:create) { required :a, :integer, opt => value } } }
          .to raise_error(ArgumentError, /:#{opt} is only supported on :string fields/)
      end
    end

    it "rejects an :in that answers neither cover? nor include?" do
      expect { permittable_class { permit_params(:create) { required :a, :integer, in: 5 } } }
        .to raise_error(ArgumentError, /:in for field :a must be a Range, a list of values .*\(got 5\)/)
    end

    # String#include? is a substring test: in: "free pro" accepted "e", "fr"
    # and "ee p" as plans.
    it "rejects a String :in, which would have matched any substring" do
      expect { permittable_class { permit_params(:create) { optional :plan, :string, in: "free pro" } } }
        .to raise_error(ArgumentError, /:in for field :plan must be a Range, a list of values .*\(got "free pro"\).*substring/)
    end

    # The Rails enum idiom: `in: Post.statuses` is a HashWithIndifferentAccess
    # of name => stored value, and Hash#include? asks about its keys.
    it "reads a Hash :in as its keys, cast like any list" do
      statuses = ActiveSupport::HashWithIndifferentAccess.new(draft: 0, published: 1)
      decl = proc do
        permit_params(:create) do
          optional :status, :string, in: statuses
          optional :tier,   :string, in: { free: "f", pro: "p" }
        end
      end
      expect(permit({ status: "published", tier: "pro" }, &decl).to_h).to eq("status" => "published", "tier" => "pro")
      expect(violations_for({ status: "0", tier: "f" }, &decl).details)
        .to eq([{ param: "status", code: "inclusion" }, { param: "tier", code: "inclusion" }])
      # A Set, so membership stays O(1) per request as Hash#include? was.
      ins = permittable_class(&decl).permit_rule_for(:create)[:fields].map { |f| f[:in] }
      expect(ins).to eq([Set["draft", "published"], Set["free", "pro"]])
      expect(ins).to all(be_frozen)
    end

    it "keeps an :in that only answers include? exactly as given, uncast" do
      allowlist = Object.new
      def allowlist.include?(value) = value.to_s.start_with?("sku-")
      decl = proc { permit_params(:create) { optional :sku, :string, in: allowlist } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in]).to be(allowlist)
      expect(permit({ sku: "sku-1" }, &decl)[:sku]).to eq("sku-1")
      expect(violations_for({ sku: "abc" }, &decl).details).to eq([{ param: "sku", code: "inclusion" }])
    end

    # The README tells an author to pass an include? object for a live list,
    # and such a list is typically filled in an initializer or
    # after_initialize, which runs AFTER eager_load! has run the declaration,
    # so it is empty then. Nothing can be known about an object used as
    # given, so emptiness is asked only of what the gem reads itself: a
    # literal list it casts, and a Range.
    it "accepts a live :in object that is empty at class load, and reads it on every request" do
      registry = Concurrent::Set.new
      decl = proc { permit_params(:create) { optional :event, :string, in: registry } }
      klass = permittable_class(&decl)
      expect(klass.permit_rule_for(:create)[:fields].first[:in]).to be(registry)
      expect(violations_for({ event: "order.paid" }, &decl).details).to eq([{ param: "event", code: "inclusion" }])

      registry << "order.paid"
      expect(permit({ event: "order.paid" }, &decl)[:event]).to eq("order.paid")
    end

    # The same unknowable contents decide a default:/example: that names a
    # member: the live object is empty at class load, so `include?` cannot
    # answer yet, and the declaration the README recommends must still load.
    it "accepts a default: and an example: naming a member of a live :in object that is empty at class load" do
      registry = Concurrent::Set.new
      decl = proc do
        permit_params(:create) do
          optional :event, :string, in: registry, default: "order.paid"
          optional :topic, :string, in: registry, example: "order.paid"
        end
      end
      fields = permittable_class(&decl).permit_rule_for(:create)[:fields]
      expect(fields.map { |f| [f[:default], f[:example]] }).to eq([["order.paid", nil], [nil, "order.paid"]])

      registry << "order.paid"
      expect(permit({}, &decl)[:event]).to eq("order.paid")
    end

    it "still checks every other rule of a default: and an example: when :in is a live object" do
      registry = Concurrent::Set.new
      expect { permittable_class { permit_params(:create) { optional :e, :string, in: registry, default: "toolong", length: 1..3 } } }
        .to raise_error(ArgumentError, /:default for field :e violates its own contract \(length\)/)
      expect { permittable_class { permit_params(:create) { optional :e, :string, in: registry, example: "x", format: /\d/ } } }
        .to raise_error(ArgumentError, /:example for field :e violates its own contract \(format\)/)
    end

    it "still refuses a default: and an example: outside a literal :in list, which the gem reads itself" do
      expect { permittable_class { permit_params(:create) { optional :e, :string, in: %w[a b], default: "c" } } }
        .to raise_error(ArgumentError, /:default for field :e violates its own contract \(inclusion\)/)
      expect { permittable_class { permit_params(:create) { optional :e, :string, in: Set["a"], example: "c" } } }
        .to raise_error(ArgumentError, /:example for field :e violates its own contract \(inclusion\)/)
      expect { permittable_class { permit_params(:create) { optional :e, :integer, in: 1..3, default: 9 } } }
        .to raise_error(ArgumentError, /:default for field :e violates its own contract \(inclusion\)/)
    end

    it "accepts an empty Set subclass that overrides include?, since that override is used as given" do
      live = Class.new(Set) { def include?(value) = super || value.to_s.start_with?("sku-") }.new
      decl = proc { permit_params(:create) { optional :sku, :string, in: live } }
      expect(permit({ sku: "sku-1" }, &decl)[:sku]).to eq("sku-1")
    end

    it "still refuses an empty literal list, which the gem reads itself and no request could satisfy" do
      expect { permittable_class { permit_params(:create) { optional :plan, :string, in: Set.new } } }
        .to raise_error(ArgumentError, /:in for :plan is empty/)
      expect { permittable_class { permit_params(:create) { optional :plan, :string, in: {} } } }
        .to raise_error(ArgumentError, /:in for :plan is empty/)
    end

    # Only Array, Set, Hash and Enumerator are lists. An app's own Enumerable
    # with its own include? — a case-insensitive allowlist, a DB-backed
    # registry — is used as given: never enumerated at class load, never
    # replaced by an exact-match copy.
    it "keeps an app's own Enumerable that defines include? as given, never enumerating it" do
      plans = Class.new do
        include Enumerable

        def each = raise("enumerated at class load")
        def include?(value) = %w[free pro].include?(value.to_s.downcase)
      end.new
      decl = proc { permit_params(:create) { optional :plan, :string, in: plans } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in]).to be(plans)
      expect(permit({ plan: "PRO" }, &decl)[:plan]).to eq("PRO")
      expect(violations_for({ plan: "gold" }, &decl).details).to eq([{ param: "plan", code: "inclusion" }])
    end

    # A Hash/Array/Set SUBCLASS overriding include? is the same story as the
    # Enumerable above, by CLASS rather than by module: `case allowed; when
    # Hash ...` matches with ===, which for a Class is is_a? — so a subclass
    # matched the branch for its ancestor and had its override silently
    # discarded, reading its raw contents (keys, elements) instead and
    # inverting which values it actually accepts. Each is kept exactly as
    # given, like any other object whose include? is the point.
    it "keeps a Hash subclass's own include?, not its keys, when the override differs from Hash's" do
      registry = Class.new(Hash) do
        def include?(value) = value.to_s.start_with?("custom-")
      end.new
      registry[:unrelated] = 1
      decl = proc { permit_params(:create) { optional :sku, :string, in: registry } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in]).to be(registry)
      expect(permit({ sku: "custom-1" }, &decl)[:sku]).to eq("custom-1")
      expect(violations_for({ sku: "unrelated" }, &decl).details).to eq([{ param: "sku", code: "inclusion" }])
    end

    it "keeps an Array subclass's own include?, not its elements" do
      allowlist = Class.new(Array) do
        def include?(value) = any? { |candidate| candidate.to_s.casecmp?(value.to_s) }
      end.new(%w[free pro])
      decl = proc { permit_params(:create) { optional :plan, :string, in: allowlist } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in]).to be(allowlist)
      expect(permit({ plan: "PRO" }, &decl)[:plan]).to eq("PRO")
      expect(violations_for({ plan: "gold" }, &decl).details).to eq([{ param: "plan", code: "inclusion" }])
    end

    it "keeps a Set subclass's own include?, not its elements" do
      fuzzy = Class.new(Set) do
        def include?(value) = any? { |candidate| candidate.to_s.include?(value.to_s) }
      end.new(%w[free pro])
      decl = proc { permit_params(:create) { optional :plan, :string, in: fuzzy } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in]).to be(fuzzy)
      expect(permit({ plan: "p" }, &decl)[:plan]).to eq("p")
      expect(violations_for({ plan: "gold" }, &decl).details).to eq([{ param: "plan", code: "inclusion" }])
    end

    # A plain Hash's keys are still cast to a Set for O(1) membership, and
    # HashWithIndifferentAccess — a Hash SUBCLASS — is the one deliberate
    # exception to the rule above: its include? override only canonicalises
    # the argument (String/Symbol) before the same key lookup, so its keys
    # are still exactly its members. It is what a Rails enum's own reader
    # (`Post.statuses`) actually returns.
    it "still reads a plain Hash and a HashWithIndifferentAccess as their keys" do
      decl = proc do
        permit_params(:create) do
          optional :status, :string, in: { draft: 0, published: 1 }
          optional :tier, :string, in: ActiveSupport::HashWithIndifferentAccess.new(free: "f", pro: "p")
        end
      end
      fields = permittable_class(&decl).permit_rule_for(:create)[:fields]
      expect(fields.map { |f| f[:in] }).to eq([Set["draft", "published"], Set["free", "pro"]])
    end

    # What makes a list is the collection's own include?, not its exact
    # class: a subclass that keeps it answers exactly what its keys or
    # elements say, like its base. Rails' `config_for(:plans)` returns an
    # ActiveSupport::OrderedOptions, a Hash subclass with Symbol keys, and
    # it was used as given — `include?("pro")` asked about a Symbol key, so
    # every request was refused.
    it "reads a Hash/Array/Set subclass that keeps its base include? as a list" do
      plans = ActiveSupport::OrderedOptions.new.update(free: { price: 0 }, pro: { price: 10 })
      tags = Class.new(Array).new(%i[new sale])
      sizes = Class.new(Set).new(%i[s m])
      decl = proc do
        permit_params(:create) do
          optional :plan, :string, in: plans
          optional :tag,  :string, in: tags
          optional :size, :string, in: sizes
        end
      end
      fields = permittable_class(&decl).permit_rule_for(:create)[:fields]
      expect(fields.map { |f| f[:in] }).to eq([Set["free", "pro"], %w[new sale], Set["s", "m"]])
      expect(permit({ plan: "pro", tag: "sale", size: "m" }, &decl).to_h).to eq("plan" => "pro", "tag" => "sale", "size" => "m")
      expect(violations_for({ plan: "gold", tag: "old", size: "xl" }, &decl).details)
        .to eq([{ param: "plan", code: "inclusion" }, { param: "tag", code: "inclusion" }, { param: "size", code: "inclusion" }])
    end

    # A gem (an instrumenting or tracing one) can PREPEND a module defining
    # include? into Array, Hash or Set, and then no object's include? is owned
    # by the class itself any more: the owner is that module. A subprocess,
    # because a prepend cannot be undone and would stay in this process for
    # every other example.
    it "still reads a plain list as a list when a gem prepends an include? into Array, Hash and Set" do
      script = <<~RUBY
        require "json"
        require "set"
        require "permittable"
        tracer = Module.new { def include?(*) = super }
        [Array, Hash, Set].each { |core| core.prepend(tracer) }
        override = Module.new { def include?(value) = super(value.to_s.downcase) }
        Shouting = Class.new(Array) { def include?(value) = super(value.to_s.downcase) }
        contract = Permittable::Contract.define do
          optional :status, :string, in: %i[draft published]
          optional :plan,   :string, in: { "free" => 1, "pro" => 2 }
          optional :size,   :string, in: Set["s", "m"]
          optional :tag,    :string, in: Shouting.new(%w[new sale])
          optional :kind,   :string, in: %w[a b].extend(override)
        end
        stored = contract.fields.to_h { |field| [field[:name].to_s, field[:in].class.name] }
        accepted = contract.call("status" => "draft", "plan" => "pro", "size" => "m", "tag" => "SALE", "kind" => "A")
        refused = contract.call("status" => "gone", "plan" => "gold", "size" => "xl")
        print JSON.generate(stored: stored, accepted: accepted.violations.map { |v| v[:param] }, refused: refused.violations.map { |v| v[:param] })
      RUBY
      lib = File.expand_path("../lib", __dir__)
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)
      expect(status).to be_success, err
      report = JSON.parse(out)
      # Every plain collection is still read as a list, so each member is
      # accepted (a list of Symbols would refuse "draft" if it were used as
      # given); a subclass and an extend that override include? are still
      # used as given, which is why "SALE" and "A" pass.
      expect(report["accepted"]).to eq([])
      expect(report["refused"]).to eq(%w[status plan size])
      expect(report["stored"]).to eq("status" => "Array", "plan" => "Set", "size" => "Set", "tag" => "Shouting", "kind" => "Array")
    end

    # The approved snapshot: a list is cast once, so a later `PLANS << "gold"`
    # is not seen. An app that needs a live list passes its own include?
    # object, which is read on every request.
    it "snapshots an Array :in at class load" do
      plans = %w[free pro]
      klass = permittable_class { permit_params(:create) { optional :plan, :string, in: plans } }
      plans << "gold"
      e = klass.new(params: { plan: "gold" })
      e.define_singleton_method(:action_name) { "create" }
      expect(e.permittable_violations).to eq([{ param: "plan", code: "inclusion" }])
    end

    # A lazy list left lazy was cast per request, and the cast's early return
    # escaped its block there as a LocalJumpError — a 500.
    it "forces a lazy :in to a list once, at class load" do
      decl = proc { permit_params(:create) { optional :n, :integer, in: %w[1 2 3].lazy.map(&:itself) } }
      field = permittable_class(&decl).permit_rule_for(:create)[:fields].first
      expect(field[:in]).to eq([1, 2, 3]).and be_frozen
      expect(permit({ n: "2" }, &decl)[:n]).to eq(2)
      expect(violations_for({ n: "4" }, &decl).details).to eq([{ param: "n", code: "inclusion" }])
      expect { permittable_class { permit_params(:create) { optional :n, :integer, in: %w[1 x].lazy.map(&:itself) } } }
        .to raise_error(ArgumentError, /:in for field :n contains "x"/)
    end

    # ActiveSupport compares a Time (or DateTime) with a Date as instants,
    # the Date standing for its midnight UTC — so that instant was the only
    # one that ever matched. It is read as that UTC date; any other instant
    # never matched a request, and fails like any never-matching member.
    it "reads a Time or DateTime member of a :date field as its date only at midnight UTC" do
      decl = proc do
        permit_params(:create) do
          optional :day, :date, in: [Time.utc(2026, 9, 5), DateTime.new(2026, 9, 6, 5, 0, 0, "+05:00")]
        end
      end
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in])
        .to eq([Date.new(2026, 9, 5), Date.new(2026, 9, 6)])
      expect(permit({ day: "2026-09-05" }, &decl)[:day]).to eq(Date.new(2026, 9, 5))
      expect(permit({ day: "2026-09-06" }, &decl)[:day]).to eq(Date.new(2026, 9, 6))

      [Time.utc(2026, 9, 5, 10), Time.new(2026, 9, 5, 0, 0, 0, "+05:00"), DateTime.new(2026, 9, 6, 23)].each do |member|
        expect { permittable_class { permit_params(:create) { optional :day, :date, in: [member] } } }
          .to raise_error(ArgumentError, /:in for field :day contains .*, which is not a valid :date \(not midnight UTC/)
      end
    end

    # A String member goes through the same cast, so it is held to the same
    # reading: "T10:00" is an instant with a time of day, not a date.
    it "refuses a String member of a :date field that names a time of day, and takes one at midnight UTC" do
      decl = proc { permit_params(:create) { optional :day, :date, in: ["2026-09-05T00:00:00Z", "Sep 6, 2026"] } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in])
        .to eq([Date.new(2026, 9, 5), Date.new(2026, 9, 6)])
      expect { permittable_class { permit_params(:create) { optional :day, :date, in: ["2026-01-01T10:00"] } } }
        .to raise_error(ArgumentError, /:in for field :day contains "2026-01-01T10:00", which is not a valid :date/)
    end

    # A request's fraction is a finite decimal, and the export prints at most
    # nine digits, so a member finer than a nanosecond (Time.at(1.1) holds
    # 1.100000000000000088817...) was published as an enum value the server
    # then refused, and no request could ever match it.
    it "refuses a :datetime :in member finer than a nanosecond, which no request could equal" do
      [Time.at(1.1).utc, Time.utc(2026, 1, 1) + 0.1, Time.utc(2026, 1, 1, 0, 0, Rational(1, 3))].each do |member|
        expect { permittable_class { permit_params(:create) { optional :at, :datetime, in: [member] } } }
          .to raise_error(ArgumentError, /:in for field :at contains .*, which is not a valid :datetime \(finer than a nanosecond/)
      end
    end

    it "still accepts a :datetime :in member to the nanosecond, and matches the request that names it" do
      member = Time.at(1, 100_000_000, :nsec).utc
      decl = proc { permit_params(:create) { optional :at, :datetime, in: [member, Time.at(1.1).utc.round(9)] } }
      expect(permit({ at: "1970-01-01T00:00:01.1Z" }, &decl)[:at]).to eq(member)
      # Time.now carries nanoseconds at most, so a member read off the clock loads.
      expect { permittable_class { permit_params(:create) { optional :at, :datetime, in: [Time.now] } } }.not_to raise_error
    end

    # The same holds for a default: and an example:. The export prints the
    # Rational third as .333333333, so a client sending the published default
    # got a different instant than the action got for an omitted field.
    it "refuses a :datetime default: or example: finer than a nanosecond, at any depth" do
      third = Time.utc(2026, 1, 1, 0, 0, Rational(1, 3))
      declarations = {
        "scalar default" => proc { optional :at, :datetime, default: third },
        "scalar example" => proc { optional :at, :datetime, example: third },
        "array default" => proc { array :ats, of: :datetime, default: [Time.utc(2026, 1, 1), third] },
        "array example" => proc { array :ats, of: :datetime, example: [third] },
        "array of hashes default" => proc {
          array :events, default: [{ at: third }] do
            required :at, :datetime
          end
        },
        "array of hashes example" => proc {
          array :events, example: [{ at: Time.at(1.1).utc }] do
            required :at, :datetime
          end
        },
        "String default" => proc { optional :at, :datetime, default: "2026-01-01T00:00:00.1234567891Z" },
        "String example" => proc { optional :at, :datetime, example: "2026-01-01T00:00:00.1234567891Z" },
        "String in an array default" => proc { array :ats, of: :datetime, default: ["2026-01-01T00:00:00.1234567891Z"] },
        "sub-field default" => proc {
          array :events, default: [{}] do
            optional :at, :datetime, default: third
          end
        }
      }
      declarations.each do |label, declaration|
        expect { permittable_class { permit_params(:create, &declaration) } }
          .to raise_error(ArgumentError, /violates its own contract.*finer than a nanosecond.*\.round\(9\)/), label
      end
    end

    it "still accepts a :datetime default: or example: to the nanosecond, a 9-digit String, and the clock" do
      exact = Time.at(1, 100_000_000, :nsec).utc
      decl = proc do
        permit_params(:create) do
          optional :at, :datetime, default: exact, example: Time.at(1.1).utc.round(9)
          optional :now, :datetime, default: Time.now, example: Time.now
          optional :str, :datetime, default: "2026-01-01T00:00:00.123456789Z", example: "2026-01-01T00:00:00.5Z"
          array :ats, of: :datetime, default: [exact], example: [Time.utc(2026, 1, 1)]
        end
      end
      expect(permit({}, &decl)[:at]).to eq(exact)
      expect(permit({}, &decl)[:ats]).to eq([exact])
    end

    # A String member is cast exactly as a request sending that string is, and
    # published as written, so any precision it spells is reachable.
    it "still accepts a String :datetime :in member with more than nine fractional digits" do
      member = "2026-01-01T00:00:00.1234567891Z"
      decl = proc { permit_params(:create) { optional :at, :datetime, in: [member] } }
      expect(permit({ at: member }, &decl)[:at]).to eq(Time.utc(2026, 1, 1, 0, 0, Rational(1_234_567_891, 10**10)))
    end

    # On a nullable field an explicit null is accepted before in: is ever
    # consulted, so a nil member only restates that; elsewhere it is a member
    # no request could equal.
    it "drops a nil :in member on a nullable field, and refuses it on any other" do
      decl = proc { permit_params(:create) { optional :tier, :string, in: [nil, "pro"], nullable: true } }
      expect(permittable_class(&decl).permit_rule_for(:create)[:fields].first[:in]).to eq(["pro"])
      expect(permit({ tier: "pro" }, &decl)[:tier]).to eq("pro")
      expect(permit({ tier: nil }, &decl).to_h).to eq("tier" => nil)
      expect { permittable_class { permit_params(:create) { optional :tier, :string, in: [nil, "pro"] } } }
        .to raise_error(ArgumentError, /:in for field :tier contains nil.*declare nullable: true/)
    end

    it "rejects an :in member that the field's own type cannot cast" do
      expect { permittable_class { permit_params(:create) { optional :n, :integer, in: %w[1 two] } } }
        .to raise_error(ArgumentError, /:in for field :n contains "two", which is not a valid :integer \(invalid_type\)/)
      expect { permittable_class { permit_params(:create) { optional :day, :date, in: ["2026-02-30"] } } }
        .to raise_error(ArgumentError, /:in for field :day contains "2026-02-30", which is not a valid :date/)
    end

    it "rejects an :in Range whose endpoints the field's values cannot be compared with" do
      expect { permittable_class { permit_params(:create) { optional :n, :integer, in: "1".."5" } } }
        .to raise_error(ArgumentError, /:in for field :n is a Range of String \("1"\.\."5"\), which a :integer value cannot be compared/)
      expect { permittable_class { permit_params(:create) { optional :s, :string, in: 1..5 } } }
        .to raise_error(ArgumentError, /:in for field :s is a Range of Integer/)
      expect { permittable_class { permit_params(:create) { optional :price, :decimal, in: .."9.99" } } }
        .to raise_error(ArgumentError, /:in for field :price is a Range of String/)
    end

    it "accepts a Range whose endpoints compare with the field's values, without rewriting it" do
      decl = proc do
        permit_params(:create) do
          optional :ratio, :float,   in: 0..Float::INFINITY
          optional :price, :decimal, in: 0..100
          optional :n,     :integer, in: 1.5..3
          optional :day,   :date,    in: (Date.new(2026, 1, 1)..)
          # ActiveSupport teaches Date#<=> to compare with a Time.
          optional :at,    :datetime, in: (Date.new(2026, 1, 1)..)
        end
      end
      fields = permittable_class(&decl).permit_rule_for(:create)[:fields]
      expect(fields.map { |f| f[:in] })
        .to eq([0..Float::INFINITY, 0..100, 1.5..3, (Date.new(2026, 1, 1)..), (Date.new(2026, 1, 1)..)])
    end

    # A NaN endpoint compares to nothing, by design — whatever it stands
    # beside, not just the field's own values — so it is not evidence of a
    # wrong-TYPED bound (a String range on an :integer) the way this check
    # otherwise exists to catch. It loads exactly like an infinite endpoint
    # already does; the exporter separately omits it, since it is never
    # `finite?`.
    it "accepts a NaN endpoint rather than reading it as an incomparable type" do
      expect { permittable_class { permit_params(:create) { optional :x, :float, in: Float::NAN.. } } }
        .not_to raise_error
      expect { permittable_class { permit_params(:create) { optional :x, :decimal, in: ..BigDecimal("NaN") } } }
        .not_to raise_error
    end

    it "rejects a bound no value could satisfy, rather than failing every request" do
      expect { permittable_class { permit_params(:create) { optional :age, :integer, in: 65..18 } } }
        .to raise_error(ArgumentError, /:in for :age is empty \(65\.\.18\)/)
      expect { permittable_class { permit_params(:create) { optional :s, :string, length: 5..2 } } }
        .to raise_error(ArgumentError, /:length for :s is empty \(5\.\.2\)/)
      expect { permittable_class { permit_params(:create) { optional :s, :string, length: 3...3 } } }
        .to raise_error(ArgumentError, /:length for :s is empty/)
      expect { permittable_class { permit_params(:create) { optional :plan, :string, in: [] } } }
        .to raise_error(ArgumentError, /:in for :plan is empty/)
      expect { permittable_class { permit_params(:create) { optional :s, :string, length: -1 } } }
        .to raise_error(ArgumentError, /:length for :s must be a non-negative Integer or a Range/)
    end

    # A length is a count: a negative or fractional end either matches
    # nothing (`..-1` rejected every value, forever) or exports a
    # minLength/maxLength the JSON Schema metaschema refuses, so Ajv would
    # reject the whole document.
    it "refuses a length: Range whose ends are not non-negative Integers" do
      [..-1, -5..-1, -2..3, 1.5..3.5, 0.5.., 1..Rational(7, 2)].each do |range|
        expect { permittable_class { permit_params(:create) { optional :s, :string, length: range } } }
          .to raise_error(ArgumentError, /:length for :s must have non-negative whole-number ends/), "expected #{range.inspect} to raise"
        expect { permittable_class { permit_params(:create) { array :a, of: :string, length: range } } }
          .to raise_error(ArgumentError, /:length for :a must have non-negative whole-number ends/), "expected #{range.inspect} to raise"
      end
    end

    # Only a fractional or negative end is a mistake: a whole-number Float or
    # Rational end (`1..10.0`) meant ten and worked before.
    it "still accepts whole-number Float and Rational ends, and exports them as integers" do
      klass = permittable_class do
        permit_params(:create) do
          optional :s, :string, length: 1..10.0
          optional :t, :string, length: 0.0...Rational(4)
        end
      end
      expect(controller(klass, params: { s: "a" * 10, t: "abc" }).permitted_params).to eq("s" => "a" * 10, "t" => "abc")
      fields = Permittable::JsonSchema.rule(klass.permit_rule_for(:create))["properties"]
      expect(fields["s"]).to include("minLength" => 1, "maxLength" => 10)
      expect(fields["t"]).to include("maxLength" => 3)
      expect(fields["s"]["maxLength"]).to be_an(Integer)
    end

    it "still reads an infinite end as an open one" do
      klass = permittable_class do
        permit_params(:create) do
          optional :s, :string, length: 2..Float::INFINITY
          optional :t, :string, length: -Float::INFINITY..3
        end
      end
      expect(controller(klass, params: { s: "abc", t: "ab" }).permitted_params).to eq("s" => "abc", "t" => "ab")
      expect(controller(klass, params: { s: "a" }).permittable_violations).to eq([{ param: "s", code: "length" }])
    end

    it "accepts an endless, beginless, or single-value bound" do
      expect { permittable_class { permit_params(:create) { optional :age, :integer, in: 18.. } } }.not_to raise_error
      expect { permittable_class { permit_params(:create) { optional :s, :string, length: ..80 } } }.not_to raise_error
      expect { permittable_class { permit_params(:create) { optional :s, :string, length: 5..5 } } }.not_to raise_error
    end

    it "rejects a required field whose length: forbids every non-empty value" do
      # "" is absent and an absent required field violates, so a required
      # string can never validly be empty — a max length of 0 leaves nothing.
      expect { permittable_class { permit_params(:create) { required :n, :string, length: 0 } } }
        .to raise_error(ArgumentError, /:length for :n is 0 on a required field/)
      expect { permittable_class { permit_params(:create) { required :n, :string, length: 0..0 } } }
        .to raise_error(ArgumentError, /:length for :n is 0 on a required field/)
      expect { permittable_class { permit_params(:create) { optional :n, :string, length: 0 } } }.not_to raise_error
    end

    it "checks a block array's default: against the block's own fields" do
      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "nonsense" => true }] do
              required :sku, :string
            end
          end
        end
      end.to raise_error(ArgumentError, /:default for array :items violates its own contract: items\[0\]\.sku \(missing\)/)

      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "sku" => %w[an array] }] do
              required :sku, :string
            end
          end
        end
      end.to raise_error(ArgumentError, /:default for array :items violates its own contract: items\[0\]\.sku \(invalid_type\)/)

      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "sku" => "a" }] do
              required :sku, :string
            end
          end
        end
      end.not_to raise_error
    end

    it "reads absence in a block array's default: the way a request does" do
      # "" is absent, so a client sending { "sku" => "" } gets `missing` — but
      # a default: is applied WITHOUT revalidation, so accepting one here
      # hands the app the exact value the contract refuses from a client.
      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "sku" => "" }] do
              required :sku, :string
            end
          end
        end
      end.to raise_error(ArgumentError, /:default for array :items violates its own contract: items\[0\]\.sku \(missing\)/)

      # normalize: runs BEFORE the absence rule at request time; a default
      # that normalizes to empty is absent for the same reason.
      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "sku" => "   " }] do
              required :sku, :string, normalize: :squish
            end
          end
        end
      end.to raise_error(ArgumentError, /:default for array :items violates its own contract: items\[0\]\.sku \(missing\)/)
    end

    it "accepts an empty value a block array's default: is allowed to carry" do
      # nullable: splits the absence rule — an explicitly-sent empty value is
      # a null, not an absence, so it is a legal thing for a default to say.
      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "sku" => "" }] do
              required :sku, :string, nullable: true
            end
          end
        end
      end.not_to raise_error

      # An optional sub-field is simply omitted when absent.
      expect do
        permittable_class do
          permit_params(:create) do
            array :items, default: [{ "sku" => "a", "note" => "" }] do
              required :sku, :string
              optional :note, :string
            end
          end
        end
      end.not_to raise_error
    end

    it "rejects a non-callable :validate" do
      expect { permittable_class { permit_params(:create) { required :a, :string, validate: :nope } } }
        .to raise_error(ArgumentError, /:validate for field :a must be callable/)
    end

    it "rejects a duplicate field in the same contract" do
      expect do
        permittable_class do
          permit_params(:create) do
            required :a
            optional :a
          end
        end
      end
        .to raise_error(ArgumentError, /:a is declared twice/)
    end

    it "rejects a type combined with a nested block" do
      expect { permittable_class { permit_params(:create) { required(:a, :string) { required :b } } } }
        .to raise_error(ArgumentError, /takes a type OR a nested block/)
    end

    it "rejects an empty nested block" do
      expect { permittable_class { permit_params(:create) { required(:a) {} } } }
        .to raise_error(ArgumentError, /nested field :a declares no sub-fields/)
    end

    it "rejects array with both of: and a block" do
      expect { permittable_class { permit_params(:create) { array(:a, of: :string) { required :b } } } }
        .to raise_error(ArgumentError, /takes of: OR a block/)
    end

    it "rejects a non-Array array default and elements violating of:" do
      expect { permittable_class { permit_params(:create) { array :a, default: "x" } } }
        .to raise_error(ArgumentError, /:default for array :a must be an Array/)
      expect { permittable_class { permit_params(:create) { array :a, of: :integer, default: ["x"] } } }
        .to raise_error(ArgumentError, /:default for array :a violates its own contract: a\[0\] \(invalid_type\)/)
    end

    it "rejects a default that violates the field's own contract" do
      expect { permittable_class { permit_params(:create) { optional :a, :string, in: %w[x y], default: "z" } } }
        .to raise_error(ArgumentError, /:default for field :a violates its own contract \(inclusion\)/)
    end

    it "rejects an unknown normalize preset, listing the presets" do
      expect { permittable_class { permit_params(:create) { optional :a, :string, normalize: :shout } } }
        .to raise_error(ArgumentError, /unknown :normalize preset :shout.*squish, strip, downcase, upcase, email/)
    end

    it "carries desc:/example: as documentation-only data the runtime never reads" do
      klass = permittable_class do
        permit_params(:create, desc: "Create a user") do
          required :name, :string, desc: "Display name", example: "Jo"
          array :tags, of: :string, example: %w[a b]
          optional(:address, desc: "Postal address") { required :city, :string }
        end
      end
      rule = klass.permit_rule_for(:create)
      expect(rule[:desc]).to eq("Create a user")
      expect(rule[:fields].first).to include(desc: "Display name", example: "Jo")
      expect(controller(klass, params: { name: "Jo" }).permitted_params.to_h).to eq("name" => "Jo")
    end

    it "rejects an example: that violates its own field's contract, like a default" do
      expect { permittable_class { permit_params(:create) { optional :plan, :string, in: %w[free pro], example: "gold" } } }
        .to raise_error(ArgumentError, /:example for field :plan violates its own contract \(inclusion\)/)
      expect { permittable_class { permit_params(:create) { array :ids, of: :integer, example: ["x"] } } }
        .to raise_error(ArgumentError, /:example for array :ids violates its own contract: ids\[0\] \(invalid_type\)/)
      expect { permittable_class { permit_params(:create) { required(:a, example: {}) { required :b } } } }
        .to raise_error(ArgumentError, /unknown option\(s\) :example for field :a/)
    end
  end

  describe "type casting" do
    it "casts integers strictly" do
      result = permit({ n: "42" }) { permit_params(:create) { required :n, :integer } }
      expect(result[:n]).to eq(42)

      e = violations_for({ n: "abc" }) { permit_params(:create) { required :n, :integer } }
      expect(e.details).to eq([{ param: "n", code: "invalid_type" }])
      expect(violations_for({ n: "4.5" }) { permit_params(:create) { required :n, :integer } }.details.first[:code]).to eq("invalid_type")
    end

    it "rejects underscore digit separators and surrounding whitespace for :integer" do
      # Integer() treats both as harmless formatting for a SOURCE LITERAL —
      # neither is how a client spells a number in a request body.
      ["1_8", " 99 "].each do |value|
        e = violations_for({ n: value }) { permit_params(:create) { required :n, :integer } }
        expect(e.details).to eq([{ param: "n", code: "invalid_type" }]), "for #{value.inspect}"
      end
    end

    it "accepts a whole Float for :integer but rejects a fractional one (JSON numbers)" do
      klass = permittable_class { permit_params(:create) { required :n, :integer } }
      expect(controller(klass, params: { n: 42.0 }).permitted_params[:n]).to eq(42)
      expect { controller(klass, params: { n: 42.5 }).permitted_params }
        .to raise_error(described_class::InvalidParameters)
    end

    it "rejects array/hash values where a scalar is expected (type confusion)" do
      e = violations_for({ n: ["1"] }) { permit_params(:create) { required :n, :integer } }
      expect(e.details).to eq([{ param: "n", code: "invalid_type" }])
      e = violations_for({ n: { x: "1" } }) { permit_params(:create) { required :n, :integer } }
      expect(e.details).to eq([{ param: "n", code: "invalid_type" }])
    end

    it "casts booleans from the strict truth set only" do
      klass = permittable_class { permit_params(:create) { required :flag, :boolean } }
      expect(controller(klass, params: { flag: "true" }).permitted_params[:flag]).to be(true)
      expect(controller(klass, params: { flag: "1" }).permitted_params[:flag]).to be(true)
      expect(controller(klass, params: { flag: "0" }).permitted_params[:flag]).to be(false)
      expect(controller(klass, params: { flag: false }).permitted_params[:flag]).to be(false)
      expect { controller(klass, params: { flag: "yes" }).permitted_params }
        .to raise_error(described_class::InvalidParameters)
    end

    # `==` made 1.0, BigDecimal("1"), Rational(1, 1) and Complex(1, 0) equal to
    # the listed 1, and a JSON `1.0` arrives as a Float: it passed as true.
    it "refuses a number other than the Integer 1 or 0 for :boolean, however it equals them" do
      klass = permittable_class { permit_params(:create) { required :flag, :boolean } }
      [1.0, 0.0, -0.0, BigDecimal("1"), BigDecimal("0"), Rational(1, 1), Complex(1, 0), 2, "1.0", "2"].each do |value|
        expect { controller(klass, params: { flag: value }).permitted_params }
          .to raise_error(described_class::InvalidParameters), value.inspect
      end
      expect(controller(klass, params: { flag: 1 }).permitted_params[:flag]).to be(true)
      expect(controller(klass, params: { flag: 0 }).permitted_params[:flag]).to be(false)
    end

    it "refuses a JSON 1.0 or 0.0 for :boolean on a request" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params(:create, unknown: :error) { optional :flag, :boolean }

        def create = render(json: { flag: permitted_params[:flag] })
      end
      { "1.0" => 422, "0.0" => 422, "1" => 200, "0" => 200 }.each do |literal, status|
        result = IntegrationHarness.dispatch(controller, :create, method: "POST", raw_json: %({"flag": #{literal}}))
        expect(result.status).to eq(status), literal
      end
    end

    it "casts float, decimal, date, and datetime" do
      result = permit({ f: "3.14", d: "19.99", day: "2026-08-15", at: "2026-08-15T10:00:00" }) do
        permit_params(:create) do
          required :f,   :float
          required :d,   :decimal
          required :day, :date
          required :at,  :datetime
        end
      end
      expect(result[:f]).to eq(3.14)
      expect(result[:d]).to eq(BigDecimal("19.99"))
      expect(result[:d]).to be_a(BigDecimal)
      expect(result[:day]).to eq(Date.new(2026, 8, 15))
      # Zoneless strings parse as UTC — deterministic across host timezones.
      expect(result[:at]).to eq(Time.utc(2026, 8, 15, 10))
    end

    it "rejects unparseable dates and datetimes" do
      expect(violations_for({ day: "not-a-day" }) do
        permit_params(:create) do
          required :day, :date
        end
      end.details.first[:code]).to eq("invalid_type")
      expect(violations_for({ at: "not-a-time" }) do
        permit_params(:create) do
          required :at, :datetime
        end
      end.details.first[:code]).to eq("invalid_type")
    end

    it "stringifies numbers and booleans for :string (JSON bodies)" do
      klass = permittable_class { permit_params(:create) { required :s } }
      expect(controller(klass, params: { s: 42 }).permitted_params[:s]).to eq("42")
      expect(controller(klass, params: { s: true }).permitted_params[:s]).to eq("true")
    end
  end

  describe "dates are parsed, never guessed" do
    let(:decl) do
      proc do
        permit_params(:create) do
          optional :on, :date
          optional :at, :datetime
        end
      end
    end

    it "accepts every format that fully specifies a date" do
      %w[2026-09-05 2026/09/05].each do |value|
        expect(permit({ on: value }, &decl)[:on]).to eq(Date.new(2026, 9, 5)), "for #{value}"
      end
      ["Sep 5, 2026", "5 September 2026"].each do |value|
        expect(permit({ on: value }, &decl)[:on]).to eq(Date.new(2026, 9, 5)), "for #{value}"
      end
    end

    # A String that carries a time or a zone is read the way a Time is: as the
    # instant it names, which is a date only at exactly midnight UTC. It used
    # to keep just the calendar day and drop the rest, so "T25:00:00Z",
    # "T99:99:99Z" and "+24:00" were accepted, and "T23:30:00-05:00" (which is
    # the next day in UTC) came back as the day before.
    #
    # Date._parse drops a zone that has no time beside it ("2026-09-05 EST"
    # reports the date alone); dropped_tail reads it back, so that is midnight
    # at -05:00 and, like "2026-09-05 00:00 EST", no date.
    it "reads a String with a time or zone as an instant, a date only at midnight UTC" do
      ["2026-09-05T00:00:00", "2026-09-05T00:00:00Z", "2026-09-05T00:00:00.000+00:00", "2026-09-05 00:00 UTC",
       "2026-09-05T05:00:00+05:00", "2026-09-04T19:00:00-05:00", "2026-09-05 UTC"].each do |value|
        expect(permit({ on: value }, &decl)[:on])
          .to be_an_instance_of(Date).and(eq(Date.new(2026, 9, 5))), "for #{value}"
      end
      ["2026-09-05T10:00:00Z", "2026-09-05T10:00:00", "2026-09-05T00:00:00-05:00", "2026-09-05T00:00:00.5Z",
       "2026-09-05T23:30:00-05:00", "2026-09-05T00:00:01Z", "2026-09-05 00:00 EST", "2026-09-05T00:00:00+05:00",
       "2026-09-05 EST",
       "2026-09-05T25:00:00Z", "2026-09-05T99:99:99Z", "2026-09-05T10:00:00+24:00", "2026-09-05T00:00:00XYZ"].each do |value|
        expect(violations_for({ on: value }, &decl).details)
          .to eq([{ param: "on", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "REJECTS input whose missing parts would be invented from today" do
      # Date.parse fills these in from the current date, so the same request
      # produced a different value depending on the day it arrived.
      {
        "09/2026" => "no day",
        "5th" => "no month or year",
        "Sept" => "no day or year",
        "September" => "no day or year"
      }.each do |value, why|
        expect(violations_for({ on: value }, &decl).details)
          .to eq([{ param: "on", code: "invalid_type" }]), "expected #{value.inspect} (#{why}) to be rejected"
      end
    end

    it "still rejects what it always rejected" do
      %w[2026-13-01 2026-02-30 nonsense T].each do |value|
        expect(violations_for({ on: value }, &decl).details)
          .to eq([{ param: "on", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "matches what Date.parse would have produced, including calendar validation" do
      # The Date is built from the parsed components rather than by parsing a
      # second time, so this pins that the two agree — leap years included.
      { "2026-09-05" => Date.new(2026, 9, 5),
        "2026/09/05" => Date.new(2026, 9, 5),
        "20260905" => Date.new(2026, 9, 5),
        "2024-02-29" => Date.new(2024, 2, 29) }.each do |value, expected|
        expect(permit({ on: value }, &decl)[:on]).to eq(expected), "for #{value}"
      end
      # 2026 is not a leap year, and there is no 30th of February in any.
      %w[2026-02-29 2026-02-30].each do |value|
        expect(violations_for({ on: value }, &decl).details)
          .to eq([{ param: "on", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "accepts a Date object unchanged" do
      expect(permit({ on: Date.new(2026, 9, 5) }, &decl)[:on]).to eq(Date.new(2026, 9, 5))
    end

    # A DateTime IS a Date (it subclasses it), so :date handed one back
    # whole, time of day included — while a Time was refused, and an in:
    # member was read as an instant. Every instant is now read the way an
    # in: member is, and the way :datetime reads a Date the other way
    # round: midnight UTC is that date, any other instant is not a date.
    it "reads a Time or DateTime as a plain Date only at midnight UTC, and refuses any other instant" do
      [DateTime.new(2026, 9, 5), DateTime.new(2026, 9, 5, 5, 0, 0, "+05:00"), Time.utc(2026, 9, 5),
       Time.utc(2026, 9, 5).in_time_zone("Tokyo")].each do |value|
        expect(permit({ on: value }, &decl)[:on])
          .to be_an_instance_of(Date).and(eq(Date.new(2026, 9, 5))), "for #{value.inspect}"
      end
      [DateTime.new(2026, 9, 5, 12), Time.utc(2026, 9, 5, 12), DateTime.new(2026, 9, 5, 0, 0, 0, "+05:00"),
       DateTime.new(2026, 9, 5, 0, 0, Rational(1, 2))].each do |value|
        expect(violations_for({ on: value }, &decl).details)
          .to eq([{ param: "on", code: "invalid_type" }]), "for #{value.inspect}"
      end
    end

    # Time#to_date keeps the instant's day NUMBER and labels it in the Julian
    # calendar before the 1582 reform, so Time.utc(1500, 1, 1) became
    # 1499-12-23 — while the string "1500-01-01" has always been that very
    # day (and :datetime reads it back by component). The instant is read
    # by its UTC components, as the String is, so both paths agree.
    it "reads a midnight-UTC Time, DateTime or TimeWithZone before 1582 as the day it names, like the String" do
      string = permit({ on: "1500-01-01" }, &decl)[:on]
      [Time.utc(1500, 1, 1), DateTime.new(1500, 1, 1, 0, 0, 0, 0, Date::GREGORIAN), DateTime.new(1500, 1, 1),
       DateTime.parse("1500-01-01T00:00:00Z"), Time.utc(1500, 1, 1).in_time_zone("Tokyo"),
       "1500-01-01T00:00:00Z"].each do |value|
        read = permit({ on: value }, &decl)[:on]
        expect(read.iso8601).to eq("1500-01-01"), "for #{value.inspect}"
        expect(read).to eq(string).and(be_an_instance_of(Date)), "for #{value.inspect}"
        expect(read.start).to eq(string.start), "for #{value.inspect}"
      end
      expect(permit({ on: Time.utc(1500, 1, 1) }, &decl)[:on]).to eq(Date.new(1500, 1, 1))
      # A modern date, as the control.
      expect(permit({ on: Time.utc(2026, 9, 5) }, &decl)[:on]).to eq(Date.new(2026, 9, 5))
    end

    it "matches a pre-1582 Time in: member and a pre-1582 Time default: against the date a request sends" do
      field = proc { permit_params(:create) { optional :on, :date, in: [Time.utc(1500, 1, 1)], default: Time.utc(1500, 1, 1) } }
      expect(permit({ on: "1500-01-01" }, &field)[:on]).to eq(Date.new(1500, 1, 1))
      expect(permit({}, &field)[:on].iso8601).to eq("1500-01-01")
      expect(permittable_class(&field).permit_rule_for(:create)[:fields].first[:in].map(&:iso8601)).to eq(["1500-01-01"])
    end

    # 1582-10-05..14 never existed in the Date calendar the String path uses
    # (the reform skipped them), so an instant on one of those days is not a
    # date: a request gets invalid_type and an in: member or default: the
    # usual class-load error naming the field, not a bare Date::Error.
    it "refuses a midnight-UTC Time on a day the 1582 reform skipped, like the String, naming the field" do
      gap = Time.utc(1582, 10, 10)
      expect(violations_for({ on: gap }, &decl).details).to eq([{ param: "on", code: "invalid_type" }])
      expect(violations_for({ on: "1582-10-10" }, &decl).details).to eq([{ param: "on", code: "invalid_type" }])
      expect { permittable_class { permit_params(:create) { optional :on, :date, in: [gap] } } }
        .to raise_error(ArgumentError, /:in for field :on contains .*, which is not a valid :date/)
      expect { permittable_class { permit_params(:create) { optional :on, :date, default: gap } } }
        .to raise_error(ArgumentError, /:default for field :on violates its own contract \(invalid_type\)/)
    end

    # The disagreements that reading caused: a noon DateTime default: was
    # stored as noon (and exported under `format: date` as a date-time), and
    # a noon DateTime was accepted on its own but refused as `inclusion` by
    # an in: naming its own date.
    it "reads a DateTime default: and a DateTime checked against in: the same way" do
      expect(permit({}) { permit_params(:create) { optional :on, :date, default: DateTime.new(2026, 1, 5) } }[:on])
        .to be_an_instance_of(Date).and(eq(Date.new(2026, 1, 5)))
      expect { permittable_class { permit_params(:create) { optional :on, :date, default: DateTime.new(2026, 1, 5, 12) } } }
        .to raise_error(ArgumentError, /:default for field :on violates its own contract \(invalid_type\)/)

      listed = proc { permit_params(:create) { optional :on, :date, in: [Date.new(2026, 1, 5)] } }
      expect(permit({ on: DateTime.new(2026, 1, 5) }, &listed)[:on]).to be_an_instance_of(Date)
      expect(violations_for({ on: DateTime.new(2026, 1, 5, 12) }, &listed).details)
        .to eq([{ param: "on", code: "invalid_type" }])
    end

    it "applies the same rule to :datetime, where the time part may be absent" do
      expect(permit({ at: "2026-09-05T10:30:00Z" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10, 30))
      # A date with no time is midnight UTC, as documented.
      expect(permit({ at: "2026-09-05" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5))
      # A time with no date used to become TODAY at that time.
      expect(violations_for({ at: "10:30" }, &decl).details).to eq([{ param: "at", code: "invalid_type" }])
      expect(violations_for({ at: "Sept" }, &decl).details).to eq([{ param: "at", code: "invalid_type" }])
    end

    # The in-process half: spec_helper has loaded ActiveSupport's DateTime
    # extensions, as a Rails app does. Without them the day moved — see the
    # clean-process example in contract_spec.
    it "reads a :datetime before 1582 in the same calendar as a Date object" do
      expect(permit({ at: "1500-01-01" }, &decl)[:at]).to eq(Time.utc(1500, 1, 1))
      expect(permit({ at: "1500-01-01T12:00:00+02:00" }, &decl)[:at]).to eq(Time.utc(1500, 1, 1, 10))
      expect(permit({ at: Date.new(1500, 1, 1) }, &decl)[:at]).to eq(Time.utc(1500, 1, 1))
      expect(permit({ on: "1500-01-01" }, &decl)[:on].strftime("%F")).to eq("1500-01-01")
    end

    # Ruby's parser reports a zone it cannot convert as a zone with no
    # offset (or one beyond a day), and DateTime.parse then reads the wall
    # clock as UTC: "+25:00", "-99:00" or an unknown abbreviation named an
    # instant hours away from the one accepted.
    it "refuses a :datetime whose stated zone or offset cannot be honoured, instead of reading it as UTC" do
      ["2026-09-05T10:30:00+24:00", "2026-09-05T10:30:00+25:00", "2026-09-05T10:30:00-99:00",
       "2026-09-05 10:30 +99", "2026-09-05 10:30 XYZ"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
      end
    end

    it "still honours every offset within a day, and named zones Ruby knows" do
      expect(permit({ at: "2026-09-05T10:30:00+14:00" }, &decl)[:at]).to eq(Time.utc(2026, 9, 4, 20, 30))
      expect(permit({ at: "2026-09-05T10:30:00+23:59" }, &decl)[:at]).to eq(Time.utc(2026, 9, 4, 10, 31))
      expect(permit({ at: "2026-09-05T10:30:00-00:00" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10, 30))
      expect(permit({ at: "2026-09-05 10:30 EST" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 15, 30))
      expect(permit({ at: "Sat, 05 Sep 2026 10:30:00 +0000" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10, 30))
    end

    # An ISO date with an offset or Z and no time of day (XSD xs:date, Java's
    # ISO_DATE) means midnight at that offset. Ruby's parser reads "-05:00"
    # there as the TIME 05:00 with its sign dropped, or drops "-0500"
    # altogether, so +05:00 and -05:00 named the same instant and neither was
    # the client's.
    it "reads an ISO date with an offset or Z but no time of day as midnight at that offset" do
      {
        "2026-09-05-05:00" => Time.utc(2026, 9, 5, 5), "2026-09-05 -05:00" => Time.utc(2026, 9, 5, 5),
        "2026-09-05 +05:00" => Time.utc(2026, 9, 4, 19), "2026-09-05 -0500" => Time.utc(2026, 9, 5, 5),
        "2026-09-05 +0530" => Time.utc(2026, 9, 4, 18, 30), "20260905-05" => Time.utc(2026, 9, 5, 5),
        "2026-09-05+00:00" => Time.utc(2026, 9, 5), "2026-09-05 -00:00" => Time.utc(2026, 9, 5),
        "20260905Z" => Time.utc(2026, 9, 5), "20260905 +0000" => Time.utc(2026, 9, 5)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
    end

    # Any other date followed by a bare offset has the offset taken for a time
    # of day or dropped, and a "T" with no time after it is read as a military
    # zone letter (T is -07:00) by any parse that gets to see it, so these are
    # refused rather than guessed at.
    it "refuses a date followed by an offset it cannot read as midnight at that offset" do
      ["2026-09-05 +24:00", "2026-09-05 -99:00", "2026-09-05+05:99", "2026-02-30Z",
       "Sep 5 2026 -05:00", "5/9/2026 -0500", "2026-09-05 -1:00:00", "2026-09-05 +5", "2026-09-05 UTC-05:00",
       "2026-09-05T", "2026-09-05t", "2026-09-05T+05:00", "2026-09-05T-0500", "20260905T-0500"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
      end
    end

    # Date._parse reads a zone only next to a time of day, so a zone NAME
    # after a date ("2026-09-05 EST") or after a year that follows the time
    # ("Sat Sep  5 10:00:00 2026 EST") is dropped, and so is an offset after
    # the year; the string was read as the wall clock in UTC, hours away from
    # the instant it names. A name Ruby knows is honoured, the rest refused.
    it "reads a zone name after a date, with or without a time, as the instant it names" do
      {
        "2026-09-05 EST" => Time.utc(2026, 9, 5, 5), "2026-09-05 PST" => Time.utc(2026, 9, 5, 8),
        "2026-09-05 est" => Time.utc(2026, 9, 5, 5), "Sep 5 2026 EST" => Time.utc(2026, 9, 5, 5),
        "2026-09-05 UTC" => Time.utc(2026, 9, 5), "2026-09-05 GMT" => Time.utc(2026, 9, 5),
        "2026-09-05 EST DST" => Time.utc(2026, 9, 5, 4),
        "2026-09-05 Eastern Standard Time" => Time.utc(2026, 9, 5, 5),
        "Sat Sep  5 10:00:00 2026 EST" => Time.utc(2026, 9, 5, 15),
        "Sat 2026-09-05 EST" => Time.utc(2026, 9, 5, 5)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
    end

    # An offset or an hour the parser dropped or misplaced is as much a
    # different instant as a dropped zone: the bare hour before an offset is
    # read as the offset's own, and the T of an ISO date-time with only an
    # hour ("2026-09-05T10") loses the hour.
    it "refuses a zone, offset or hour the parser dropped or misplaced" do
      ["2026-09-05 XYZ", "2026-09-05 10 -05:00", "12:00 2026-09-05 -05:00", "Sat Sep  5 10:00:00 2026 UTC-05:00",
       "2026-09-05T10", "2026-09-05T10Z", "2026-09-05T1030", "2026-09-05T10-05:00", "2026-09-05T10 EST",
       "2026-09-05 10 EST", "Sat Sep  5 10:00:00 2026 XYZ"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
      end
    end

    # git log, `date` and Time#to_s write the offset AFTER the year, where
    # Date._parse drops it; the time of day beside it is the client's own, so
    # the offset is read back (and is refused where a misread hour shows the
    # parser took the offset for the time).
    it "reads the offset after the year of git's and ctime's date format" do
      {
        "Sat Sep 5 10:00:00 2026 +0000" => Time.utc(2026, 9, 5, 10), "Sat Sep 5 10:00:00 2026 -0500" => Time.utc(2026, 9, 5, 15),
        "Sep 5 10:00:00 2026 +0000" => Time.utc(2026, 9, 5, 10), "Sat Sep 5 10:00 2026 +0000" => Time.utc(2026, 9, 5, 10),
        "Sat Sep  5 10:00:00 2026 +05:30" => Time.utc(2026, 9, 5, 4, 30)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
      ["Sat Sep 5 00:00:00 2026 +0000", "Sat Sep 5 00:00:00 2026 -0000", "Sat Sep 5 00:00:00 2026 +00:00"].each do |value|
        expect(permit({ on: value }, &decl)[:on]).to be_an_instance_of(Date).and(eq(Date.new(2026, 9, 5))), value
      end
      ["Sat Sep 5 00:00:00 2026 -0500", "Sat Sep 5 10:00:00 2026 +0000", "Sat Sep 5 10:00:00 2026 +24:00"].each do |value|
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
      expect(violations_for({ at: "Sat Sep 5 10:00:00 2026 +24:00" }, &decl).details)
        .to eq([{ param: "at", code: "invalid_type" }])
    end

    # An era word does not hide the zone behind it, and a zone name may start
    # with an initial (Windows names do).
    it "reads a zone name after an era word, and one that starts with an initial" do
      {
        "2026-09-05 BC EST" => Time.utc(-2025, 9, 5, 5), "5 Sep 2026 BC EST" => Time.utc(-2025, 9, 5, 5),
        "2026-09-05 BC" => Time.utc(-2025, 9, 5), "2026-09-05 AD EST" => Time.utc(2026, 9, 5, 5),
        "2026-09-05 W. Europe Standard Time" => Time.utc(2026, 9, 4, 23)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
    end

    # A dotted era ("A.D.") or initial ("A.") is not the military zone Ruby
    # reads it as (A is +01:00), and a single letter is never a zone here.
    it "reads a dotted era or a lone initial after a date as no zone" do
      ["2026-09-05 A.D.", "2026-09-05 a.d.", "2026-09-05 A. D.", "2026-09-05 C.E.", "2026-09-05 A.", "2026-09-05 a."].each do |value|
        expect(permit({ at: value }, &decl)[:at]).to eq(Time.utc(2026, 9, 5)), value
        expect(permit({ on: value }, &decl)[:on]).to eq(Date.new(2026, 9, 5)), value
      end
      expect(permit({ at: "2026-09-05 A.D. EST" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 5))
    end

    # An hour before an era word or a lone initial is lost by the parser
    # ("2026-09-05 10 A.D." reports the date alone), so it is refused as
    # "2026-09-05 10 EST" is, not read as midnight.
    it "refuses an hour that precedes an era word or a lone initial" do
      ["2026-09-05 10 A.D.", "2026-09-05 10 A.", "2026-09-05 10 W.", "2026-09-05 10 a", "2026-09-05 10 AD",
       "2026-09-05 10 CE", "2026-09-05 10 C.E.", "2026-09-05 10 AD EST", "2026-09-05 10 A.D. EST",
       "Sep 5 2026 10 A.", "Sep 5 2026 10 A.D.", "2026-09-05 10 Z", "2026-09-05 10 GMT+5"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    # An offset written straight after a zone name and no time ("GMT+5") is
    # read by Ruby next to a time of day only; here it is midnight at that
    # offset, or refused when Ruby does not honour it.
    it "reads an offset glued to a zone name after a date as midnight at that offset" do
      {
        "2026-09-05 GMT+5" => Time.utc(2026, 9, 4, 19), "2026-09-05 GMT-5" => Time.utc(2026, 9, 5, 5),
        "2026-09-05 UTC+0530" => Time.utc(2026, 9, 4, 18, 30), "Sep 5 2026 UTC+5" => Time.utc(2026, 9, 4, 19),
        "2026-09-05 UTC+0" => Time.utc(2026, 9, 5), "2026-09-05 GMT-0" => Time.utc(2026, 9, 5)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
      ["2026-09-05 UTC+0", "2026-09-05 GMT-0"].each do |value|
        expect(permit({ on: value }, &decl)[:on]).to eq(Date.new(2026, 9, 5)), value
      end
      ["2026-09-05 GMT+5", "2026-09-05 UTC+0530", "2026-09-05 UTC+99", "2026-09-05 EST+5", "2026-09-05 Z+5"].each do |value|
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
      ["2026-09-05 UTC+99", "2026-09-05 EST+5", "2026-09-05 Z+5", "2026-09-05 UTC+0560", "2026-09-05 UTC+1234567",
       "2026-09-05 10 AD GMT+5", "2026-09-05 10 a GMT+5", "2026-09-05 10 A.D. UTC+0530", "2026-09-05 10 EST GMT+5",
       "2026-09-05 EST GMT+5", "2026-09-05 10 AD GMT+0"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    # The head before a glued offset may be any date String, and a zero or
    # two-digit offset is as valid as "+5".
    it "does not refuse a valid head or offset in front of a glued zone" do
      ["Sat, 05 Sep 2026 GMT+5", "5 Sep 2026 AD GMT+5", "2026-09-05 GMT+12", "2026-09-05 GMT+1200"].each do |value|
        expected = value.include?("+12") ? Time.utc(2026, 9, 4, 12) : Time.utc(2026, 9, 4, 19)
        expect(permit({ at: value }, &decl)[:at]).to eq(expected), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
      ["2026-09-05 GMT+0", "2026-09-05 UTC+0000", "2026-09-05 GMT-00"].each do |value|
        expect(permit({ at: value }, &decl)[:at]).to eq(Time.utc(2026, 9, 5)), value
        expect(permit({ on: value }, &decl)[:on]).to eq(Date.new(2026, 9, 5)), value
      end
      expect(violations_for({ at: "2026-09-05 GMT+120" }, &decl).details).to eq([{ param: "at", code: "invalid_type" }])
    end

    # "W. Europe" is the military zone W to Ruby, which is no zone here, and
    # the rest of it would be dropped; like any unknown word after a date it
    # is refused. The whole name is a zone Ruby knows.
    it "refuses an initial-led word that is not a zone name, and keeps the Windows names" do
      ["2026-09-05 W. Europe", "2026-09-05 A. foo"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
      expect(permit({ at: "2026-09-05 W. Europe Standard Time" }, &decl)[:at]).to eq(Time.utc(2026, 9, 4, 23))
    end

    # Any word after a complete date that is not a day name or an era is
    # taken for a zone, and one Ruby does not know is not honoured.
    it "refuses an unknown word after a date" do
      ["2026-09-05 foo", "2026-09-05 noon", "2026-09-05 BC foo", "2026-09-05 W. Nowhere Standard Time"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    # Date._parse reads what it can find and says nothing of the rest, so text
    # after (or before, or between) a complete date was dropped and the
    # String taken as the date alone: "2026-01-15\n2099-12-31" passed an
    # in: range for January, "2026-01-01 <script>" was a date. A part of the
    # String it read nothing from is refused, as "2026-01-01 hello" always was.
    it "refuses text the parser read nothing from, around a date or a date-time" do
      ["2026-01-01xyz", "2026-01-15\n2099-12-31", "2026-01-01 <script>", "2026-01-01;DROP", "2026-01-01\u200b",
       "\u200b2026-01-01", "2026-01-01 \u0000", "2026-01-01 2026-02-02", "xyz 2026-01-01", "2026-01-01 (2099-12-31)",
       "2026-01-01#frag", "2026-01-01 OR 1=1", "Sep 5 2026\u200b", "GMT+5 2026-09-05", "Sep 5 junk 2026",
       "2026-09-05 10:30 12", "2026-09-05 10:30:00Z xyz", "2026-09-05 10:30:00 +0200 xyz", "Sat, 05 Sep 2026 10:00:00 GMT xyz",
       "2026-09-05 10:30\u200b", "2026-09-05T10:30:00Z pm", "2026-01-01 EST xyz", "xyz 2026-01-01 EST",
       "(Sat) 2026-01-15\n2099-12-31", "2026-01-15 (Sat) 2099-12-31", "2026-01-15 <script> (Thu)", "2026-01-15 xyz (Thu)",
       "2026-01-15 10:00 (PST) xyz", "2026-09-05 06:00:00 EDT -0700",
       "2026-09-05 10:00 EST UTC PST GMT", "2026-09-05 10:00 UTC EST", "2026-09-05T10:00+01:00[Europe/London] xyz",
       "Sat Sep 05 2026 10:00:00 GMT+0200 (GMT-05:00)", "Sat Sep 05 2026 10:00:00 GMT+0200 (UTC+3)",
       "2026-09-05 at", "Sep 5 2026 at", "2026-09-05 10:00 at"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    it "refuses such text on a request, before an in: range can be met with the date it hid" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params :create, unknown: :error do
          optional :d, :date, in: Date.new(2026, 1, 1)..Date.new(2026, 1, 31)
        end

        def create = render(json: { d: permitted_params[:d] })
      end
      ["2026-01-01xyz", "2026-01-15\n2099-12-31", "2026-01-01 <script>"].each do |value|
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", params: { d: value }).status).to eq(422), value
      end
      expect(IntegrationHarness.dispatch(controller, :create, method: "POST", params: { d: "2026-01-15" }).status).to eq(200)
    end

    it "still reads every date String the parser accounts for in full" do
      {
        "Sat, 05 Sep 2026 10:00:00 -0500 (CDT)" => Time.utc(2026, 9, 5, 15),
        "Sat Sep 05 2026 10:00:00 GMT-0500 (Central Daylight Time)" => Time.utc(2026, 9, 5, 15),
        "2026-09-05 10:00:00.5 +0000 UTC m=+0.000123456" => Time.utc(2026, 9, 5, 10, 0, 0.5),
        "2026-09-05 10:00:00 -0500 CDT m=+12.5" => Time.utc(2026, 9, 5, 15),
        "Sat Sep 5 10:00:00 UTC 2026" => Time.utc(2026, 9, 5, 10), "2026-09-05 10:30 am" => Time.utc(2026, 9, 5, 10, 30),
        "2026-09-05 12pm" => Time.utc(2026, 9, 5, 12), "2026-09-05 10:00 PM" => Time.utc(2026, 9, 5, 22),
        "1st Jan 2026" => Time.utc(2026, 1, 1), "22nd Jan 2026" => Time.utc(2026, 1, 22),
        "Saturday, September 5, 2026" => Time.utc(2026, 9, 5),
        "20260905T100000Z" => Time.utc(2026, 9, 5, 10), "2026-09-05 EST DST" => Time.utc(2026, 9, 5, 4),
        "2026-09-05," => Time.utc(2026, 9, 5), "2026-09-05\n" => Time.utc(2026, 9, 5), "\t2026-09-05\t" => Time.utc(2026, 9, 5),
        # An offset or zone name that repeats the one read (TimeWithZone#inspect, Go, Ruby's own to_s).
        "2026-09-05 06:00:00.000000000 EDT -04:00" => Time.utc(2026, 9, 5, 10),
        "Sat, 05 Sep 2026 06:00:00.000000000 EDT -04:00" => Time.utc(2026, 9, 5, 10),
        "2026-09-05 10:00:00 UTC +00:00" => Time.utc(2026, 9, 5, 10), "2026-09-05 10:00:00 +0000 +0000" => Time.utc(2026, 9, 5, 10),
        "2026-09-05 06:00:00 -0400 EDT" => Time.utc(2026, 9, 5, 10), "2026-09-05 22:00 PM" => Time.utc(2026, 9, 5, 22),
        "September 5, 2026 at 10:00 AM" => Time.utc(2026, 9, 5, 10),
        # Chrome's toString for a zone with no long name: the remark repeats the offset.
        "Sat Sep 05 2026 10:00:00 GMT+0200 (GMT+02:00)" => Time.utc(2026, 9, 5, 8),
        "Sat Sep 05 2026 10:00:00 GMT+0200 (UTC+2)" => Time.utc(2026, 9, 5, 8),
        # RFC 9557 zone ids and annotations, which the offset governs, and remarks in any script.
        "2026-09-05T10:00+01:00[Europe/London]" => Time.utc(2026, 9, 5, 9),
        "2026-09-05T06:00-04:00[America/New_York]" => Time.utc(2026, 9, 5, 10),
        "2026-09-05T10:00:00Z[Etc/UTC]" => Time.utc(2026, 9, 5, 10),
        "2026-09-05T10:00:00+09:00[Asia/Tokyo][u-ca=japanese]" => Time.utc(2026, 9, 5, 1),
        "Sat Sep 05 2026 06:00:00 GMT-0400 (heure d\u2019\u00e9t\u00e9 de l\u2019Est)" => Time.utc(2026, 9, 5, 10),
        "Sat Sep 05 2026 12:00:00 GMT+0200 (Ora legale dell\u2019Europa centrale)" => Time.utc(2026, 9, 5, 10)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
      ["Sep 5th 2026", "5 Sep 2026 BC", "2026-09-05 CE", "2026-09-05 A. D.", "2026-09-05 Sat", "Sat Sep 05 2026 (UTC)"].each do |value|
        expect { permit({ on: value }, &decl) }.not_to raise_error, value
      end
    end

    # Browser Date#toString in a locale whose zone name has a comma, an "&" or a
    # bracket of its own: the remark repeats the offset, in any script.
    it "reads a remark in brackets that holds a comma, an ampersand or a nested bracket" do
      {
        "Sat Sep 05 2026 11:00:00 GMT+0300 (Москва, стандартное время)" => Time.utc(2026, 9, 5, 8),
        "Sat Sep 05 2026 13:00:00 GMT+0500 (Екатеринбург, стандартное время)" => Time.utc(2026, 9, 5, 8),
        "Sat Sep 05 2026 11:00:00 GMT+0300 (Израиль, летнее время)" => Time.utc(2026, 9, 5, 8),
        "Sat Sep 05 2026 11:00:00 GMT+0300 (שעון ישראל (קיץ))" => Time.utc(2026, 9, 5, 8),
        "Sat Sep 05 2026 06:00:00 GMT-0200 (St. Pierre & Miquelon Daylight Time)" => Time.utc(2026, 9, 5, 8)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
      expect(permit({ on: "Sat Sep 05 2026 00:00:00 GMT+0000 (Москва, время)" }, &decl)[:on])
        .to eq(Date.new(2026, 9, 5))
    end

    it "still refuses text after such a remark, and a remark that holds a number" do
      ["Sat Sep 05 2026 11:00:00 GMT+0300 (Moscow, Standard Time) xyz", "Sat Sep 05 2026 11:00:00 GMT+0300 (2099)",
       "Sat Sep 05 2026 11:00:00 GMT+0300 (Moscow, 2099)", "Sat Sep 05 2026 11:00:00 GMT+0300 (Moscow (2099))",
       "Sat Sep 05 2026 11:00:00 GMT+0300 (Moscow, Standard Time",
       "2026-01-15 (2099-12-31)"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
      end
    end

    # Go's time.String() and `date` print the numeric offset, then the zone's
    # abbreviation as a label; Ruby's table maps some of those to another offset
    # (CST is -06:00, IST is not +01:00). The offset read is the one the client sent.
    it "reads the numeric offset when a zone abbreviation follows it as a label" do
      {
        "2026-09-05 10:00:00 +0800 CST" => Time.utc(2026, 9, 5, 2), "2026-09-05 10:00:00 +0800 CST m=+0.001" => Time.utc(2026, 9, 5, 2),
        "2026-09-05 10:00:00 +0800 PST" => Time.utc(2026, 9, 5, 2), "2026-09-05 10:00:00 +0100 IST" => Time.utc(2026, 9, 5, 9),
        "2026-09-05 10:00:00 +0400 GST" => Time.utc(2026, 9, 5, 6), "2026-09-05 10:00:00 -0230 NDT" => Time.utc(2026, 9, 5, 12, 30),
        "2026-09-05 10:00:00 -0400 PST" => Time.utc(2026, 9, 5, 14)
      }.each do |value, instant|
        expect(permit({ at: value }, &decl)[:at]).to eq(instant), value
      end
    end

    it "still refuses two zones that disagree, and a word that is no zone after an offset" do
      ["Sat, 05 Sep 2026 18:00:00.000000000 CST +08:00", "2026-09-05 06:00:00 EDT -0700", "2026-09-05 10:00 +02:00 +03:00",
       "2026-09-05 10:00:00 +0800 CST CST", "2026-09-05 10:00:00 +0800 CST xyz", "2026-09-05 10:00 +0200 xyz",
       "2026-09-05 10:00:00 +0800 CST +0900"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
      end
    end

    # Java's ZonedDateTime#toString: the zone id is a bracketed suffix, and the offset governs.
    it "reads an RFC 9557 suffix whose zone id holds a colon" do
      ["2026-09-05T10:00+01:00[GMT+01:00]", "2026-09-05T10:00+01:00[UTC+01:00]"].each do |value|
        expect(permit({ at: value }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 9)), value
      end
      ["2026-09-05T10:00+01:00[Europe/Paris]junk", "2026-09-05T10:00+01:00[GMT+01:00]junk",
       "2026-09-05T10:00+01:00[GMT+01:00] xyz", "2026-09-05T10:00+01:00[GMT+01:00"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
      end
    end

    # A CSV or text file saved as UTF-8 with a signature starts with U+FEFF.
    it "drops one leading byte-order mark, and no other invisible character" do
      expect(permit({ at: "﻿2026-09-05" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5))
      expect(permit({ at: "﻿2026-09-05T10:00:00Z" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10))
      expect(permit({ on: "﻿2026-09-05" }, &decl)[:on]).to eq(Date.new(2026, 9, 5))
      ["﻿﻿2026-09-05", "2026-09-05﻿", "2026-09-0﻿5", "​2026-09-05", "﻿​2026-09-05",
       "‎2026-09-05", "2026-09-05​"].each do |value|
        expect(violations_for({ at: value }, &decl).details).to eq([{ param: "at", code: "invalid_type" }]), value
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    it "holds an in: member and a default: written with a zone name to the same reading" do
      listed = proc { permit_params(:create) { optional :at, :datetime, in: ["2026-09-05 EST"] } }
      expect(permit({ at: Time.utc(2026, 9, 5, 5) }, &listed)[:at]).to eq(Time.utc(2026, 9, 5, 5))
      expect(permit({}) { permit_params(:create) { optional :at, :datetime, default: "2026-09-05 EST" } }[:at])
        .to eq(Time.utc(2026, 9, 5, 5))
      expect { permittable_class { permit_params(:create) { optional :on, :date, in: ["2026-09-05 EST"] } } }
        .to raise_error(ArgumentError, /:in for field :on contains "2026-09-05 EST", which is not a valid :date/)
      expect { permittable_class { permit_params(:create) { optional :on, :date, default: "2026-09-05 EST" } } }
        .to raise_error(ArgumentError, /:default for field :on violates its own contract \(invalid_type\)/)
      expect { permittable_class { permit_params(:create) { optional :at, :datetime, in: ["2026-09-05T10"] } } }
        .to raise_error(ArgumentError, /:in for field :at contains "2026-09-05T10"/)
      expect(permit({}) { permit_params(:create) { optional :on, :date, default: "2026-09-05 UTC" } }[:on])
        .to eq(Date.new(2026, 9, 5))
    end

    it "applies the same readings to :date, which holds only midnight UTC" do
      ["2026-09-05 UTC", "2026-09-05 GMT", "2026-09-05 Sat", "Sep 5 2026 Saturday"].each do |value|
        expect(permit({ on: value }, &decl)[:on]).to be_an_instance_of(Date).and(eq(Date.new(2026, 9, 5))), value
      end
      ["2026-09-05 EST", "2026-09-05 PST", "2026-09-05 XYZ", "2026-09-05 10 -05:00", "Sat Sep  5 10:00:00 2026 -0500",
       "12:00 2026-09-05 -05:00", "2026-09-05T10", "2026-09-05T10Z", "Sat Sep  5 10:00:00 2026 EST"].each do |value|
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    it "still reads a time with its offset, a date alone, and a letter after a date as no zone" do
      expect(permit({ at: "2026-09-05 05:00 -05:00" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10))
      expect(permit({ at: "2026-09-05T05:00-05:00" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10))
      expect(permit({ at: "2026-09-05 10:00 -5" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 15))
      expect(permit({ at: "Sat, 05 Sep 2026 05:00:00 -0500" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10))
      expect(permit({ at: "2026-09-05 10:00 PM" }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 22))
      ["2026-09-05", "20260905", "2026-9-5", "05-Sep-2026", "2026 Sep 5th", "2026-09-05 a", "2026-09-05 Z",
       "2026-09-05 Sat", "Sep 5 2026 AD"].each do |value|
        expect(permit({ at: value }, &decl)[:at]).to eq(Time.utc(2026, 9, 5)), value
      end
    end

    # The offset belongs to the instant: midnight at -05:00 is 05:00 UTC,
    # which a Date cannot hold, as for any other string with a time of day.
    it "reads a :date with a zero offset as that day, and refuses any other date followed by an offset" do
      ["2026-09-05+00:00", "2026-09-05 -00:00", "20260905Z", "20260905 +0000", "2026-09-05"].each do |value|
        expect(permit({ on: value }, &decl)[:on]).to be_an_instance_of(Date).and(eq(Date.new(2026, 9, 5))), value
      end
      ["2026-09-05 -05:00", "2026-09-05 +05:00", "2026-09-05-05:00", "2026-09-05 -0500", "5/9/2026 -0500",
       "2026-09-05 +5", "2026-09-05 +24:00", "2026-09-05T", "2026-09-05T+05:00", "20260905T-0500"].each do |value|
        expect(violations_for({ on: value }, &decl).details).to eq([{ param: "on", code: "invalid_type" }]), value
      end
    end

    it "accepts Time, DateTime and Date objects for :datetime, normalising to UTC" do
      expect(permit({ at: Time.utc(2026, 9, 5, 10, 30) }, &decl)[:at]).to eq(Time.utc(2026, 9, 5, 10, 30))
      expect(permit({ at: DateTime.new(2026, 9, 5, 10, 30, 0, "+07:00") }, &decl)[:at])
        .to eq(Time.utc(2026, 9, 5, 3, 30))
      expect(permit({ at: Date.new(2026, 9, 5) }, &decl)[:at]).to eq(Time.utc(2026, 9, 5))
    end
  end

  describe "the parts Rails' date_select, datetime_select and time_select submit" do
    # `on(1i)` is the year, `(2i)` the month, `(3i)` the day, `(4i)` the hour,
    # `(5i)` the minute and `(6i)` the second: what strong parameters passes
    # through for `permit(:on)`, and ActiveRecord assembles.
    let(:decl) do
      proc do
        permit_params(:create, root: :event, unknown: :error) do
          optional :on, :date
          optional :at, :datetime
        end
      end
    end
    let(:date) { { "on(1i)" => "2026", "on(2i)" => "10", "on(3i)" => "17" } }
    let(:time) { { "at(1i)" => "2026", "at(2i)" => "10", "at(3i)" => "17", "at(4i)" => "09", "at(5i)" => "30" } }

    it "reads a :date from (1i)-(3i), handing the action the field's own key only" do
      expect(permit({ event: date }, &decl).to_h).to eq("on" => Date.new(2026, 10, 17))
      # Each part is read without its leading zeros and then padded. Joined
      # as sent, Date._parse reads "2026-007-5" as May 7th.
      expect(permit({ event: { "on(1i)" => "2026", "on(2i)" => "007", "on(3i)" => "5" } }, &decl)[:on])
        .to eq(Date.new(2026, 7, 5))
    end

    it "reads a :datetime from (1i)-(5i) as UTC, like any zoneless value, with (6i) seconds or 00" do
      expect(permit({ event: time }, &decl).to_h).to eq("at" => Time.utc(2026, 10, 17, 9, 30))
      expect(permit({ event: time.merge("at(6i)" => "15") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 9, 30, 15))
    end

    it "runs the value they make through the field's own cast and rules" do
      ruled = proc do
        permit_params(:create) { optional :on, :date, in: Date.new(2026, 1, 1).., transform: ->(d) { d.strftime("%A") } }
      end
      expect(permit(date, &ruled)[:on]).to eq("Saturday")
      expect(violations_for(date.merge("on(1i)" => "2025"), &ruled).details).to eq([{ param: "on", code: "inclusion" }])
    end

    it "reads a date part sent blank (a select left on its prompt) exactly as the field sent empty" do
      blank = { "on(1i)" => "", "on(2i)" => "", "on(3i)" => nil }
      expect(permit({ event: blank }, &decl).to_h).to eq({})
      expect(violations_for(blank) { permit_params(:create) { required :on, :date } }.details)
        .to eq([{ param: "on", code: "missing" }])
      expect(permit(blank) { permit_params(:create) { optional :on, :date, nullable: true } }.to_h).to eq("on" => nil)
      expect(permit(blank) { permit_params(:create) { optional :on, :date, default: Date.new(2026, 1, 1) } }.to_h)
        .to eq("on" => Date.new(2026, 1, 1))
    end

    # ActiveRecord reads the same parts as nil when ANY of (1i)-(3i) is blank:
    # ActiveModel::Type::Date.new.cast({1 => nil, 2 => nil, 3 => 1}) is nil.
    # Rails fills a discarded part through a hidden input even when the visible
    # selects sit on their prompts (discard_day: true sends (3i)=1), so a form
    # nobody touched reaches the contract with some parts filled.
    it "reads the field as sent empty when any one of (1i)-(3i) is blank, whatever the others hold" do
      {
        "the year" => date.merge("on(1i)" => ""),
        "the month" => date.merge("on(2i)" => ""),
        "the day" => date.merge("on(3i)" => nil),
        "year and month, day filled in" => { "on(1i)" => "", "on(2i)" => "", "on(3i)" => "1" },
        # The blank one need only be among those sent: ActiveModel reads the
        # Hash {2 => nil, 3 => 1} and {1 => 2026, 2 => nil} as nil too.
        "a blank month, the year not sent" => { "on(2i)" => "", "on(3i)" => "1" },
        "a blank month, the day not sent" => { "on(1i)" => "2026", "on(2i)" => "" }
      }.each do |why, parts|
        expect(permit({ event: parts }, &decl).to_h).to eq({}), why
        expect(permit(parts) { permit_params(:create) { optional :on, :date, nullable: true } }.to_h)
          .to eq("on" => nil), why
        expect(violations_for(parts) { permit_params(:create) { required :on, :date } }.details)
          .to eq([{ param: "on", code: "missing" }]), why
      end
      # A :datetime too, even when its time parts are filled.
      expect(permit({ event: time.merge("at(2i)" => "") }, &decl).to_h).to eq({})
    end

    it "reads a :datetime's time parts sent blank as 00 once the date parts are there, as ActiveModel does" do
      midnight = Time.utc(2026, 10, 17)
      expect(permit({ event: time.merge("at(4i)" => "", "at(5i)" => "") }, &decl)[:at]).to eq(midnight)
      expect(permit({ event: time.merge("at(4i)" => "", "at(6i)" => "") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 0, 30))
      expect(permit({ event: time.merge("at(5i)" => nil, "at(6i)" => "") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 9))
      expect(permit({ event: time.merge("at(6i)" => "") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 9, 30))
    end

    # date_select on a datetime column sends (1i)-(3i) only, and so does
    # datetime_select with discard_hour: ActiveModel::Type::DateTime casts
    # {1 => 2026, 2 => 10, 3 => 17} to midnight, and so does the field.
    it "reads a :datetime's time parts missing as 00 once the date parts are there, as ActiveModel does" do
      date_only = time.slice("at(1i)", "at(2i)", "at(3i)")
      expect(permit({ event: date_only }, &decl)[:at]).to eq(Time.utc(2026, 10, 17))
      expect(permit({ event: date_only }, &decl)[:at])
        .to eq(ActiveModel::Type::DateTime.new.cast({ 1 => 2026, 2 => 10, 3 => 17 }))
      expect(permit({ event: time.except("at(5i)") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 9))
      expect(permit({ event: time.except("at(4i)") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 0, 30))
      expect(permit({ event: date_only.merge("at(6i)" => "15") }, &decl)[:at]).to eq(Time.utc(2026, 10, 17, 0, 0, 15))
    end

    it "reads a non-negative Integer part as ActiveRecord does, and still refuses the other non-String parts" do
      expect(permit({ event: { "on(1i)" => 2026, "on(2i)" => 10, "on(3i)" => 17 } }, &decl)[:on])
        .to eq(Date.new(2026, 10, 17))
      {
        "a negative Integer" => date.merge("on(2i)" => -1),
        "a Float" => date.merge("on(2i)" => 10.0),
        "true" => date.merge("on(2i)" => true),
        "a Symbol" => date.merge("on(2i)" => :'10'),
        "a month no select offers" => date.merge("on(2i)" => 100)
      }.each do |why, parts|
        expect(violations_for({ event: parts }, &decl).details).to eq([{ param: "event.on", code: "invalid_type" }]), why
      end
    end

    it "is invalid_type on the field's own path when the parts do not make a value, and never raises" do
      {
        "a part missing" => date.except("on(3i)"),
        "a signed part" => date.merge("on(2i)" => "+7"),
        "a part that is not a number" => date.merge("on(2i)" => "Oct"),
        "a fraction" => date.merge("on(3i)" => "1.5"),
        "a month no select offers" => date.merge("on(2i)" => "100"),
        "a day the month lacks" => date.merge("on(2i)" => "2", "on(3i)" => "30"),
        "an array part" => date.merge("on(1i)" => ["2026"]),
        "a hash part" => date.merge("on(1i)" => { "y" => "2026" }),
        "a part that is not valid UTF-8" => date.merge("on(1i)" => "20\xFF6"),
        "a :datetime sent only time parts" => time.slice("at(4i)", "at(5i)"),
        "a :datetime sent a year and an hour but no month or day" => time.slice("at(1i)", "at(4i)"),
        "a minute past the hour" => time.merge("at(5i)" => "60")
      }.each do |why, parts|
        field = parts.keys.first[/\A\w+/]
        expect(violations_for({ event: parts }, &decl).details)
          .to eq([{ param: "event.#{field}", code: "invalid_type" }]), why
      end
    end

    it "keeps a declared :date or :datetime field's own parts out of the unknown-keys check, and only those" do
      expect(permit({ event: date.merge(time) }, &decl).keys).to eq(%w[on at])
      strays = { "off(1i)" => "2026", "on(4i)" => "9", "at(7i)" => "1", "title(1i)" => "x" }
      e = violations_for({ event: date.merge(strays) }) do
        permit_params(:create, root: :event, unknown: :error) do
          optional :on, :date
          optional :at, :datetime
          optional :title, :string
        end
      end
      expect(e.details).to eq(strays.keys.map { |key| { param: "event.#{key}", code: "unknown" } })
    end

    # Strong parameters lets `on(1i)`-`(3i)` through `permit(:on)` and
    # ActiveRecord assigns them AFTER the plain `on`, so parts the contract
    # never read would overwrite the value it validated. They are therefore
    # not consumed when the key is sent: `unknown:` sees them as it sees any
    # other undeclared key.
    it "lets the field's own key win for the value when both are sent, the parts staying subject to unknown:" do
      both = date.merge("on" => "2026-01-02")
      e = violations_for({ event: both }, &decl)
      expect(e.details).to eq(date.keys.map { |key| { param: "event.#{key}", code: "unknown" } })

      ignoring = proc do
        permit_params(:create, root: :event) { optional :on, :date }
      end
      expect(permit({ event: both }, &ignoring).to_h).to eq("on" => Date.new(2026, 1, 2))
      # Even parts that would make no value: the key is read, they are not.
      expect(permit({ event: both.merge("on(2i)" => "Oct") }, &ignoring).to_h).to eq("on" => Date.new(2026, 1, 2))
    end

    it "logs the parts sent beside the field's own key under unknown: :log, and still reads the key" do
      klass = permittable_class { permit_params(:create, root: :event, unknown: :log) { optional :on, :date } }
      messages = []
      logger = Object.new
      logger.define_singleton_method(:warn) { |msg| messages << msg }
      c = controller(klass, params: { event: date.merge("on" => "2026-01-02") })
      c.define_singleton_method(:logger) { logger }
      expect(c.permitted_params.to_h).to eq("on" => Date.new(2026, 1, 2))
      expect(messages.join).to include("event.on(1i)", "event.on(2i)", "event.on(3i)")
    end

    it "leaves a part the contract declares as a field of its own to that field" do
      result = permit(date) do
        permit_params(:create) do
          optional :on, :date
          optional :'on(1i)', :integer
        end
      end
      expect(result.to_h).to eq("on(1i)" => 2026)
    end

    it "leaves the request's own params as they arrived" do
      c = controller(permittable_class(&decl), params: { event: date })
      c.permitted_params
      expect(c.params[:event]).to eq(date)
    end

    it "hands monitor mode's action the value it used to drop, and the raw parts when it reports" do
      klass = permittable_class { permit_params(:create, root: :event, mode: :monitor) { optional :on, :date } }
      expect(controller(klass, params: { event: date }).permitted_params.to_h).to eq("on" => Date.new(2026, 10, 17))
      bad = date.merge("on(2i)" => "13")
      expect(controller(klass, params: { event: bad }).permitted_params.to_h).to eq(bad)
    end
  end

  describe "numbers the type cannot faithfully hold" do
    let(:decl) do
      proc do
        permit_params(:create) do
          optional :f, :float
          optional :d, :decimal
        end
      end
    end

    def rejected(key, value, &decl)
      violations_for({ key => value }, &decl).details
    end

    it "rejects a :float that overflowed to Infinity" do
      ["1e400", "-1e400", "1#{"0" * 400}"].each do |value|
        expect(rejected(:f, value, &decl)).to eq([{ param: "f", code: "invalid_type" }]), "for #{value[0, 12]}"
      end
    end

    it "rejects a :float that underflowed to zero, losing the whole value" do
      ["1e-400", "-1e-400", "0.1e-400"].each do |value|
        expect(rejected(:f, value, &decl)).to eq([{ param: "f", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "rejects a :float Numeric too small for a Float, as it does the same number sent as a String" do
      [BigDecimal("1e-400"), BigDecimal("-1e-400"), Rational(1, 10**400), Rational(-1, 10**400)].each do |value|
        expect(rejected(:f, value, &decl)).to eq([{ param: "f", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "still accepts a Numeric that is zero, or that a Float can hold, down to the smallest subnormal" do
      [0, 0.0, -0.0, BigDecimal("0"), Rational(0)].each do |value|
        expect(permit({ f: value }, &decl)[:f]).to eq(0.0), "for #{value.inspect}"
      end
      [5e-324, BigDecimal("1e-300"), Rational(1, 10**300), 1, 2**70].each do |value|
        expect(permit({ f: value }, &decl)[:f]).to eq(value.to_f), "for #{value.inspect}"
      end
    end

    it "still accepts a genuine zero, however it is spelled" do
      ["0", "0.0", "-0.0", "0e10", "0.0000"].each do |value|
        expect(permit({ f: value }, &decl)[:f]).to eq(0.0), "for #{value}"
      end
    end

    # BigDecimal's exponent is bounded too: it overflows to Infinity (already
    # refused) and underflows to zero, silently, so :decimal kept a value
    # :float refuses by the same rule.
    it "rejects a :decimal that underflowed to zero, like a :float" do
      ["1e-99999999999999999999", "-5e-99999999999999999999", "0.1e-99999999999999999999"].each do |value|
        expect(rejected(:d, value, &decl)).to eq([{ param: "d", code: "invalid_type" }]), "for #{value}"
      end
      expect(permit({ d: "1e-400" }, &decl)[:d]).to eq(BigDecimal("1e-400"))
      ["0", "-0.0", "0e-99999999999999999999"].each do |value|
        expect(permit({ d: value }, &decl)[:d]).to be_zero, "for #{value}"
      end
    end

    # BigDecimal keeps an exponent of 4e18 exactly, and the cast accepted a
    # 22-byte string holding one, but anything that formats it — a database
    # adapter quoting it, JSON rendering, a log line — builds its plain
    # form: NoMemoryError, or with a smaller exponent, gigabytes from a few
    # bytes of request.
    it "rejects a :decimal string whose plain form would dwarf what was sent" do
      %w[1e4000000000000000000 1e-4000000000000000000 1e1000000000 -2.5e-100000 1e1001].each do |value|
        expect(rejected(:d, value, &decl)).to eq([{ param: "d", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "still accepts a :decimal up to a thousand digits each way, and any digits spelled out in full" do
      expect(permit({ d: "1e400" }, &decl)[:d]).to eq(BigDecimal("1e400"))
      expect(permit({ d: "1e999" }, &decl)[:d]).to eq(BigDecimal("1e999"))
      expect(permit({ d: "-1e-999" }, &decl)[:d]).to eq(BigDecimal("-1e-999"))
      long = "9" * 1500
      expect(permit({ d: long }, &decl)[:d]).to eq(BigDecimal(long))
      tiny = "0.#{'0' * 1500}1"
      expect(permit({ d: tiny }, &decl)[:d]).to eq(BigDecimal(tiny))
    end

    it "rejects non-finite Float objects for both numeric types" do
      [Float::INFINITY, -Float::INFINITY, Float::NAN].each do |value|
        expect(rejected(:f, value, &decl)).to eq([{ param: "f", code: "invalid_type" }]), "for :float #{value}"
        expect(rejected(:d, value, &decl)).to eq([{ param: "d", code: "invalid_type" }]), "for :decimal #{value}"
      end
    end

    it "rejects the literal strings a client could send for a :decimal" do
      # BigDecimal("NaN") succeeds where Float("NaN") raises, so :decimal
      # accepted these while :float did not.
      %w[NaN Infinity -Infinity].each do |value|
        expect(rejected(:d, value, &decl)).to eq([{ param: "d", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "rejects underscore digit separators and surrounding whitespace for :float and :decimal" do
      # Float()/BigDecimal() treat both as harmless formatting for a SOURCE
      # LITERAL, same leniency as the :integer version of this rule above.
      ["1_8.5", " 1.5 "].each do |value|
        expect(rejected(:f, value, &decl)).to eq([{ param: "f", code: "invalid_type" }]), "for :float #{value.inspect}"
        expect(rejected(:d, value, &decl)).to eq([{ param: "d", code: "invalid_type" }]), "for :decimal #{value.inspect}"
      end
    end

    it "keeps accepting the large exponents BigDecimal genuinely represents" do
      expect(permit({ d: "1e400" }, &decl)[:d]).to eq(BigDecimal("1e400"))
      expect(permit({ d: "0.0000000000000000001" }, &decl)[:d]).to eq(BigDecimal("1e-19"))
    end

    it "leaves ordinary numbers alone" do
      result = permit({ f: "1.5", d: "2.50" }, &decl)
      expect(result[:f]).to eq(1.5)
      expect(result[:d]).to eq(BigDecimal("2.5"))
      expect(permit({ f: 3, d: 4 }, &decl).to_h).to eq("f" => 3.0, "d" => BigDecimal("4"))
    end

    # Rational#to_s is "1/2", which BigDecimal cannot read, so a :decimal
    # used to refuse every Rational, a whole one (3r) included.
    it "accepts a Rational for a :decimal when its decimal expansion is exact" do
      {
        Rational(1, 2) => BigDecimal("0.5"), 3r => BigDecimal("3"), Rational(-7, 4) => BigDecimal("-1.75"),
        Rational(1, 8) => BigDecimal("0.125"), Rational(3, 40) => BigDecimal("0.075"), Rational(0) => BigDecimal("0"),
        Rational(1, 2**200) => BigDecimal("#{5**200}e-200"), Rational((10**400) + 1, 5) => BigDecimal("2#{"0" * 399}.2")
      }.each do |value, expected|
        cast = permit({ d: value }, &decl)[:d]
        expect(cast).to be_a(BigDecimal), "for #{value}"
        expect(cast).to eq(expected), "for #{value}"
      end
    end

    it "refuses a Rational for a :decimal when no decimal can hold it exactly" do
      [Rational(1, 3), Rational(-2, 3), Rational(1, 7), Rational(1, 6), Rational(1, (10**400) * 3)].each do |value|
        expect(rejected(:d, value, &decl)).to eq([{ param: "d", code: "invalid_type" }]), "for #{value}"
      end
    end

    it "accepts a Rational as a :decimal default: and reads a :float the same" do
      klass = permittable_class { permit_params(:create) { optional :d, :decimal, default: 1 / 2r } }
      expect(controller(klass).permitted_params[:d]).to eq(BigDecimal("0.5"))
      expect(permit({ f: Rational(1, 2) }, &decl)[:f]).to eq(0.5)
    end
  end

  # Every case here is CLIENT input that used to raise out of the contract —
  # a 500 where the request deserved a 422. Each must produce a violation.
  describe "client input is a violation, never an exception" do
    # Valid-looking text with a truncated UTF-8 sequence: "caf" + the first
    # byte of "é". A literal, so its encoding is UTF-8 and it is not valid.
    let(:malformed) { "caf\xC3" }

    # PostgreSQL refuses a text value holding U+0000 ("string contains null
    # byte"), so one kept by :string was a 500 at the INSERT.
    it "refuses a String holding a NUL byte as invalid_type, for :string and what builds on it" do
      decl = proc do
        permit_params(:create) do
          optional :s, :string
          optional :e, :string, format: :email
          optional :q, :string, normalize: :squish
          optional :j, :json
          array :tags, of: :string
        end
      end
      expect(violations_for({ s: "a\u0000b", e: "a\u0000@b.com", q: "a\u0000b", tags: %W[ok a\u0000] }, &decl).details)
        .to contain_exactly({ param: "s", code: "invalid_type" }, { param: "e", code: "invalid_type" },
                            { param: "q", code: "invalid_type" }, { param: "tags[1]", code: "invalid_type" })
      expect(violations_for({ s: "a\u0000".encode("UTF-16LE") }, &decl).details)
        .to eq([{ param: "s", code: "invalid_type" }])
      # :json is the app's own opaque data; a NUL inside it is left alone.
      expect(permit({ j: { "a" => "b\u0000" }, s: "ok" }, &decl)[:j]).to eq({ "a" => "b\u0000" })
    end

    it "does not run an array's validate: over the nils of elements that failed to cast" do
      decl = proc { permit_params(:create) { array :ids, of: :integer, validate: ->(a) { a.sum < 100 } } }
      expect(violations_for({ ids: ["x", 2] }, &decl).details).to eq([{ param: "ids[0]", code: "invalid_type" }])
      # Still runs over a fully-cast array.
      expect(violations_for({ ids: [1, 200] }, &decl).details).to eq([{ param: "ids", code: "invalid" }])
      expect(permit({ ids: %w[1 2] }, &decl)[:ids]).to eq([1, 2])
    end

    it "pays for that by not reporting an array-level verdict alongside element violations" do
      # The accepted trade-off: the duplicate surfaces only once ids[1] is fixed.
      decl = proc { permit_params(:create) { array :ids, of: :integer, validate: ->(a) { a.uniq.size == a.size || :duplicate } } }
      expect(violations_for({ ids: [1, "x", 1] }, &decl).details).to eq([{ param: "ids[1]", code: "invalid_type" }])
      expect(violations_for({ ids: [1, 2, 1] }, &decl).details).to eq([{ param: "ids", code: "duplicate" }])
    end

    it "does not run an array-of-hashes validate: over elements that violated" do
      decl = proc do
        permit_params(:create) do
          array :items, validate: ->(a) { a.sum { |i| i.fetch(:qty) } < 10 } do
            required :qty, :integer
          end
        end
      end
      expect(violations_for({ items: [{ qty: "x" }, { qty: 1 }] }, &decl).details)
        .to eq([{ param: "items[0].qty", code: "invalid_type" }])
    end

    it "does not run an array's transform: once its validate: has failed" do
      decl = proc do
        permit_params(:create) do
          array :ids, of: :integer, validate: ->(a) { a.all?(&:positive?) }, transform: ->(a) { a.map { Math.sqrt(_1) } }
        end
      end
      expect(violations_for({ ids: [1, -4] }, &decl).details).to eq([{ param: "ids", code: "invalid" }])
      expect(permit({ ids: [1, 4] }, &decl)[:ids]).to eq([1.0, 2.0])
    end

    it "still runs an array-of-hashes validate: when the only element violations are undeclared keys" do
      decl = proc do
        permit_params(:create, unknown: :error) do
          array :items, validate: ->(a) { a.sum { |i| i.fetch(:qty) } < 10 || :too_many } do
            required :qty, :integer
          end
        end
      end
      expect(violations_for({ items: [{ qty: 6, extra: 1 }, { qty: 6 }] }, &decl).details)
        .to contain_exactly({ param: "items[0].extra", code: "unknown" }, { param: "items", code: "too_many" })
    end

    it "tells an undeclared key from a sub-field whose own validate: happens to return :unknown" do
      decl = proc do
        permit_params(:create, unknown: :error) do
          array :items, validate: ->(a) { a.all? { |i| i.fetch(:country) } } do
            required :country, :string, validate: ->(v) { v == "NZ" || :unknown }
          end
        end
      end
      expect(violations_for({ items: [{ country: "XX" }] }, &decl).details)
        .to eq([{ param: "items[0].country", code: "unknown" }])
    end

    it "rejects a non-finite Float given to an :integer" do
      decl = proc do
        permit_params(:create) do
          optional :n, :integer
          array :ns, of: :integer
        end
      end
      [Float::NAN, Float::INFINITY, -Float::INFINITY].each do |value|
        expect(violations_for({ n: value, ns: [value] }, &decl).details)
          .to eq([{ param: "n", code: "invalid_type" }, { param: "ns[0]", code: "invalid_type" }]), "for #{value}"
      end
      expect(permit({ n: 3.0 }, &decl)[:n]).to eq(3)
    end

    it "rejects a String that is not valid in its encoding as invalid_type" do
      expect(violations_for({ s: malformed }) { permit_params(:create) { required :s, :string } }.details)
        .to eq([{ param: "s", code: "invalid_type" }])
    end

    it "rejects it before any normalize: preset runs" do
      Permittable::NORMALIZERS.each_key do |preset|
        e = violations_for({ s: malformed }) { permit_params(:create) { required :s, :string, normalize: preset } }
        expect(e.details).to eq([{ param: "s", code: "invalid_type" }]), "for normalize: :#{preset}"
      end
    end

    it "never hands it to an app's own normalize: proc" do
      decl = proc { permit_params(:create) { required :s, :string, normalize: ->(_v) { raise "must not run" } } }
      expect(violations_for({ s: malformed }, &decl).details).to eq([{ param: "s", code: "invalid_type" }])
    end

    it "rejects it before format: runs, for a Regexp and a preset alike" do
      [/\Acaf/, :email].each do |format|
        e = violations_for({ s: malformed }) { permit_params(:create) { required :s, :string, format: format } }
        expect(e.details).to eq([{ param: "s", code: "invalid_type" }]), "for format: #{format.inspect}"
      end
    end

    it "rejects it as an array element and as a sub-field of an array of hashes" do
      decl = proc do
        permit_params(:create) do
          array :tags, of: :string
          array :people do
            required :name, :string, normalize: :squish
          end
        end
      end
      expect(violations_for({ tags: ["ok", malformed], people: [{ name: malformed }] }, &decl).details)
        .to eq([{ param: "tags[1]", code: "invalid_type" }, { param: "people[0].name", code: "invalid_type" }])
    end

    it "rejects it for every other scalar type too" do
      %i[integer float decimal boolean date datetime].each do |type|
        e = violations_for({ v: malformed }) { permit_params(:create) { required :v, type } }
        expect(e.details).to eq([{ param: "v", code: "invalid_type" }]), "for :#{type}"
      end
    end

    it "leaves well-formed non-ASCII text alone" do
      decl = proc { permit_params(:create) { required :s, :string, normalize: :squish, format: /\Acafé\z/ } }
      expect(permit({ s: "  café " }, &decl)[:s]).to eq("café")
    end

    it "refuses a malformed authored default: at class load, like any other contract violation" do
      expect { permittable_class { permit_params(:create) { optional :s, :string, normalize: :strip, default: "caf\xC3" } } }
        .to raise_error(ArgumentError, /:default for field :s violates its own contract \(invalid_type\)/)
    end

    # Rails' `skip_parameter_encoding` / `param_encoding` hand a controller
    # binary or other-encoding Strings ON PURPOSE, so a :string value is kept
    # exactly as it arrived. Other encodings are only ever converted for
    # INSPECTION — a number is parsed from a UTF-8 copy of its text — and
    # never for the value handed back.
    describe "Strings in other encodings: converted for inspection, never for the value" do
      def utf16(text) = text.encode("UTF-16LE")
      def in_encoding(bytes, encoding) = bytes.dup.force_encoding(encoding)

      it "parses a number, boolean or date from a UTF-8 copy of its text, not its bytes" do
        decl = proc do
          permit_params(:create) do
            optional :n, :integer
            optional :d, :decimal
            optional :f, :float
            optional :flag, :boolean
            optional :on, :date
            array :ns, of: :integer
          end
        end
        result = permit({ n: utf16("12"), d: utf16("12.5"), f: utf16("1.5"), flag: utf16("true"),
                          on: utf16("2026-09-05"), ns: [utf16("7")] }, &decl)
        expect(result.to_h).to eq("n" => 12, "d" => BigDecimal("12.5"), "f" => 1.5, "flag" => true,
                                  "on" => Date.new(2026, 9, 5), "ns" => [7])
      end

      it "refuses a number whose text has no UTF-8 reading" do
        # Windows-1252 leaves 0x81 undefined, so there is nothing to parse.
        e = violations_for({ n: in_encoding("1\x81", "Windows-1252") }) { permit_params(:create) { required :n, :integer } }
        expect(e.details).to eq([{ param: "n", code: "invalid_type" }])
      end

      it "hands a :string back in the encoding it arrived in, bytes unchanged" do
        decl = proc { permit_params(:create) { required :s, :string } }
        [
          "caf\xE9".b, # Latin-1 bytes under skip_parameter_encoding
          "caf\xC3".b,
          "テスト".encode("Shift_JIS"),
          utf16("café"),
          in_encoding("caf\x81", "Windows-1252")
        ].each do |value|
          out = permit({ s: value }, &decl)[:s]
          expect([out.encoding, out.b]).to eq([value.encoding, value.b]), "for #{value.encoding}"
        end
      end

      it "still normalizes a String of another encoding where the preset can, in that encoding" do
        out = permit({ s: " caf\xE9 ".b }) { permit_params(:create) { required :s, :string, normalize: :strip } }[:s]
        expect(out).to eq("caf\xE9".b).and(have_attributes(encoding: Encoding::BINARY))
      end

      it "leaves the value as it is when normalize: cannot be applied to its encoding" do
        value = utf16(" café ")
        out = permit({ s: value }) { permit_params(:create) { required :s, :string, normalize: :squish } }[:s]
        expect(out).to eq(value)
      end

      it "still raises an app's own normalize: bug on ordinary UTF-8 input" do
        decl = proc { permit_params(:create) { required :s, :string, normalize: ->(_v) { raise ArgumentError, "app bug" } } }
        expect { permit({ s: "ok" }, &decl) }.to raise_error(ArgumentError, "app bug")
      end

      # The rescue in apply_normalize exists so a BUILT-IN preset can decline
      # an encoding it cannot handle. It must not become a bypass for an
      # app's own normalize: Proc: its raise is a business rule, not an
      # encoding failure, and swallowing it on non-UTF-8 input would let
      # exactly that input skip validation a UTF-8 request could not.
      it "still raises a custom normalize: Proc's own ArgumentError/EncodingError on non-UTF-8 input" do
        [
          ["Shift_JIS", "テスト".encode("Shift_JIS")],
          ["Windows-1252", in_encoding("caf\xE9", "Windows-1252")],
          ["binary with a high byte", "caf\xE9".b]
        ].each do |label, value|
          [ArgumentError, EncodingError].each do |error_class|
            decl = proc do
              permit_params(:create) { required :s, :string, normalize: ->(_v) { raise error_class, "business rule violated" } }
            end
            expect { permit({ s: value }, &decl) }.to raise_error(error_class, "business rule violated"), "for #{label}/#{error_class}"
          end
        end
      end

      it "reports format: that cannot be applied to a String's encoding as a format violation" do
        decl = proc { permit_params(:create) { required :s, :string, format: /\Acafé\z/ } }
        [utf16("café"), "caf\xC3\xA9".b, "テスト".encode("Shift_JIS")].each do |value|
          expect(violations_for({ s: value }, &decl).details).to eq([{ param: "s", code: "format" }]), "for #{value.encoding}"
        end
        # An ASCII-only pattern applies to binary bytes, as it always did.
        expect(permit({ s: "caf\xE9".b }) { permit_params(:create) { required :s, :string, format: /\Acaf/ } }[:s])
          .to eq("caf\xE9".b)
      end

      it "refuses a String that is not valid in its OWN encoding, whatever the type" do
        lone_surrogate = in_encoding("\x00\xD8", "UTF-16LE")
        %i[string integer].each do |type|
          e = violations_for({ s: lone_surrogate }) { permit_params(:create) { required :s, type } }
          expect(e.details).to eq([{ param: "s", code: "invalid_type" }]), "for :#{type}"
        end
      end
    end

    describe "an undeclared key the client spelled in bytes that are not UTF-8" do
      it "is reported under a UTF-8 param, so the 422 can be rendered" do
        e = violations_for({ "caf\xC3" => 1, "ok".encode("UTF-16LE") => 2, "user" => { "x\xFF" => 3 } }) do
          permit_params(:create, unknown: :error) do
            optional :user do
              optional :name, :string
            end
          end
        end
        expect(e.details).to contain_exactly(
          { param: "caf�", code: "unknown" }, { param: "ok", code: "unknown" }, { param: "user.x�", code: "unknown" }
        )
        expect(e.details.map { |d| d[:param] }).to all(satisfy { |p| p.encoding == Encoding::UTF_8 && p.valid_encoding? })
        expect { e.details.to_json }.not_to raise_error
        expect(e.message).to be_valid_encoding
      end

      it "is logged in UTF-8 under unknown: :log, rather than raising while building the line" do
        klass = permittable_class { permit_params(:create, unknown: :log) { required :name, :string } }
        c = controller(klass, params: { "name" => "a", "caf\xC3" => 1, "ok".encode("UTF-16LE") => 2 })
        messages = []
        logger = Object.new
        logger.define_singleton_method(:warn) { |msg| messages << msg }
        c.define_singleton_method(:logger) { logger }

        expect(c.permitted_params.to_h).to eq("name" => "a")
        # The prose-escaping fix in #63 makes this MORE informative than a
        # plain U+FFFD replacement: the invalid byte is shown as \xC3 rather
        # than lost, but it still never raises and is always valid UTF-8.
        expect(messages.join).to include('caf\xC3', "ok").and(be_valid_encoding)
      end

      it "converts only the undeclared keys, never the declared ones a request walks through" do
        allow(Permittable::Coercion).to receive(:reportable_text).and_call_original
        decl = proc do
          permit_params(:create, unknown: :error) do
            required :name, :string
            optional(:address) { optional :city, :string }
            array(:items) { optional :sku, :string }
          end
        end
        permit({ name: "a", address: { city: "b" }, items: [{ sku: "c" }] }, &decl)
        expect(Permittable::Coercion).not_to have_received(:reportable_text)

        violations_for({ name: "a", stray: 1 }, &decl)
        expect(Permittable::Coercion).to have_received(:reportable_text).once
      end
    end

    it "passes a :json field's contents through unexamined — the gem runs no string operation on them" do
      decl = proc { permit_params(:create) { optional :meta, :json, max_depth: 3 } }
      expect(permit({ meta: { "note" => malformed, "list" => [malformed] } }, &decl)[:meta][:note]).to eq(malformed)
    end
  end

  describe "validations" do
    it "checks in: as Range (cover) and as Array (inclusion)" do
      decl = proc { permit_params(:create) { required :age, :integer, in: 18..120 } }
      expect(permit({ age: "30" }, &decl)[:age]).to eq(30)
      expect(violations_for({ age: "12" }, &decl).details).to eq([{ param: "age", code: "inclusion" }])

      e = violations_for({ plan: "gold" }) { permit_params(:create) { required :plan, :string, in: %w[free pro] } }
      expect(e.details.first[:code]).to eq("inclusion")
    end

    # The members used to be compared as authored against the CAST value, so
    # a :string field listing Symbols rejected every request — while its
    # exported enum, which stringifies Symbols, advertised the very values it
    # refused.
    it "casts in: members with the field's own type, so Symbols work on a :string field" do
      decl = proc { permit_params(:create) { optional :status, :string, in: %i[draft published], default: "draft" } }
      expect(permit({ status: "published" }, &decl)[:status]).to eq("published")
      expect(permit({}, &decl)[:status]).to eq("draft")
      expect(violations_for({ status: "archived" }, &decl).details).to eq([{ param: "status", code: "inclusion" }])
    end

    it "casts String in: members on an :integer field, and any listed spelling on a :date field" do
      decl = proc { permit_params(:create) { optional :n, :integer, in: %w[1 2 3] } }
      expect(permit({ n: "2" }, &decl)[:n]).to eq(2)
      expect(permit({ n: 3 }, &decl)[:n]).to eq(3)
      expect(violations_for({ n: "4" }, &decl).details).to eq([{ param: "n", code: "inclusion" }])

      decl = proc { permit_params(:create) { optional :day, :date, in: ["2026-09-05", Date.new(2026, 9, 6)] } }
      expect(permit({ day: "Sep 5, 2026" }, &decl)[:day]).to eq(Date.new(2026, 9, 5))
      expect(permit({ day: "2026-09-06" }, &decl)[:day]).to eq(Date.new(2026, 9, 6))
    end

    it "stores the cast members frozen, deduplicated, and in the container they were given in" do
      decl = proc do
        permit_params(:create) do
          optional :n,    :integer, in: ["1", 1, "01", 2]
          optional :tier, :string,  in: Set[:free, :pro]
        end
      end
      n, tier = permittable_class(&decl).permit_rule_for(:create)[:fields]
      expect(n[:in]).to eq([1, 2]).and be_frozen
      expect(tier[:in]).to eq(Set["free", "pro"]).and be_frozen
      expect(tier[:in]).to all(be_frozen)
    end

    it "checks format on strings" do
      decl = proc { permit_params(:create) { required :zip, :string, format: /\A\d{5}\z/ } }
      expect(permit({ zip: "12345" }, &decl)[:zip]).to eq("12345")
      expect(violations_for({ zip: "12a45" }, &decl).details).to eq([{ param: "zip", code: "format" }])
    end

    it "checks length as a Range and as an exact Integer" do
      decl = proc { permit_params(:create) { required :name, :string, length: 1..3 } }
      expect(violations_for({ name: "toolong" }, &decl).details).to eq([{ param: "name", code: "length" }])

      exact = proc { permit_params(:create) { required :code, :string, length: 2 } }
      expect(permit({ code: "ab" }, &exact)[:code]).to eq("ab")
      expect(violations_for({ code: "abc" }, &exact).details.first[:code]).to eq("length")
    end

    it "normalizes before validating (presets and Procs)" do
      email = permit({ email: "  Jo@Example.COM " }) do
        permit_params(:create) { required :email, :string, normalize: :email, format: /\A\S+@\S+\z/ }
      end
      expect(email[:email]).to eq("jo@example.com")

      squished = permit({ name: "  a   b  " }) { permit_params(:create) { required :name, :string, normalize: :squish } }
      expect(squished[:name]).to eq("a b")

      custom = permit({ sku: "ab-1" }) { permit_params(:create) { required :sku, :string, normalize: ->(v) { v.upcase } } }
      expect(custom[:sku]).to eq("AB-1")
    end

    it "treats a value that NORMALIZES to empty as absent, like any other empty value" do
      decl = proc do
        permit_params(:create) do
          required :name, :string, normalize: :squish
          optional :plan, :string, normalize: :strip, default: "free"
          optional :note, :string, normalize: :strip, nullable: true
        end
      end
      expect(violations_for({ name: "   " }, &decl).details).to eq([{ param: "name", code: "missing" }])
      expect(permit({ name: "a", plan: "  " }, &decl)[:plan]).to eq("free")
      expect(permit({ name: "a", note: "  " }, &decl)[:note]).to be_nil
      expect(permit({ name: "  a   b  " }, &decl)[:name]).to eq("a b")
    end

    it "normalizes exactly once per value" do
      calls = 0
      counting = lambda do |v|
        calls += 1
        v.strip
      end
      result = permit({ name: " a " }) { permit_params(:create) { required :name, :string, normalize: counting } }

      expect(result[:name]).to eq("a")
      expect(calls).to eq(1)
    end

    it "runs a custom validate: — falsy fails as 'invalid', a Symbol fails as that code, truthy passes" do
      falsy = proc { permit_params(:create) { required :n, :integer, validate: ->(v) { v.even? } } }
      expect(permit({ n: "4" }, &falsy)[:n]).to eq(4)
      expect(violations_for({ n: "3" }, &falsy).details).to eq([{ param: "n", code: "invalid" }])

      coded = proc { permit_params(:create) { required :n, :integer, validate: ->(v) { v.even? || :must_be_even } } }
      expect(violations_for({ n: "3" }, &coded).details).to eq([{ param: "n", code: "must_be_even" }])
    end
  end

  describe "format: presets" do
    def format_violations(value, preset)
      violations_for({ v: value }) { permit_params(:create) { required :v, :string, format: preset } }.details
    end

    it "accepts the same emails URI::MailTo::EMAIL_REGEXP does, which is what apps write by hand" do
      expect(permit({ v: "a.b+c@example.co.uk" }) { permit_params(:create) { required :v, :string, format: :email } }[:v])
        .to eq("a.b+c@example.co.uk")
      expect(format_violations("nope", :email)).to eq([{ param: "v", code: "format" }])
      expect(Permittable::FORMATS[:email][:pattern]).to eq(URI::MailTo::EMAIL_REGEXP)
    end

    it "matches a canonical UUID in either case, and nothing else" do
      %w[123e4567-e89b-12d3-a456-426614174000 123E4567-E89B-12D3-A456-426614174000].each do |uuid|
        expect(permit({ v: uuid }) { permit_params(:create) { required :v, :string, format: :uuid } }[:v]).to eq(uuid)
      end
      %w[123e4567e89b12d3a456426614174000 123e4567-e89b-12d3-a456-42661417400 zzz].each do |bad|
        expect(format_violations(bad, :uuid)).to eq([{ param: "v", code: "format" }]), "for #{bad}"
      end
    end

    it "matches an http(s) URL and rejects other schemes or whitespace" do
      expect(permit({ v: "https://a.example/x?y=1" }) { permit_params(:create) { required :v, :string, format: :url } }[:v])
        .to eq("https://a.example/x?y=1")
      ["ftp://a.example", "javascript:alert(1)", "http://a b", "example.com"].each do |bad|
        expect(format_violations(bad, :url)).to eq([{ param: "v", code: "format" }]), "for #{bad}"
      end
    end

    it "matches a lowercase hyphenated slug" do
      expect(permit({ v: "my-post-2" }) { permit_params(:create) { required :v, :string, format: :slug } }[:v])
        .to eq("my-post-2")
      ["My-Post", "-leading", "trailing-", "double--hyphen", "under_score"].each do |bad|
        expect(format_violations(bad, :slug)).to eq([{ param: "v", code: "format" }]), "for #{bad}"
      end
    end

    it "resolves the preset to its Regexp on the frozen field, and remembers the name" do
      klass = permittable_class { permit_params(:create) { required :v, :string, format: :uuid } }
      field = klass.permit_rule_for("create")[:fields].first
      expect(field[:format]).to be_a(Regexp)
      expect(field[:format_name]).to eq(:uuid)
    end

    it "leaves a Regexp passed directly alone, with no preset name" do
      klass = permittable_class { permit_params(:create) { required :v, :string, format: /\Ax\z/ } }
      field = klass.permit_rule_for("create")[:fields].first
      expect(field[:format]).to eq(/\Ax\z/)
      expect(field.key?(:format_name)).to be(false)
    end

    it "rejects an unknown preset at class load, listing the presets" do
      expect { permittable_class { permit_params(:create) { required :v, :string, format: :postcode } } }
        .to raise_error(ArgumentError,
                        /unknown :format preset :postcode for field :v \(presets: email, uuid, url, slug, hostname, or pass a Regexp\)/)
    end

    it "still refuses format: on a non-string field" do
      expect { permittable_class { permit_params(:create) { required :v, :integer, format: :uuid } } }
        .to raise_error(ArgumentError, /:format is only supported on :string fields/)
    end

    it "checks an authored default:/example: against the resolved preset at class load" do
      expect { permittable_class { permit_params(:create) { optional :v, :string, format: :slug, default: "Nope" } } }
        .to raise_error(ArgumentError, /:default for field :v violates its own contract \(format\)/)
    end
  end

  describe "rule ordering: the cheap bound before the expensive one" do
    # A Regexp subclass, so it satisfies any `format:` type check while
    # recording whether the contract ever consulted it.
    let(:spy_format) do
      Class.new(Regexp) do
        def consulted?
          !!@consulted
        end

        def match?(value)
          @consulted = true
          super
        end
      end.new("\\A[a-z]+\\z")
    end

    it "does not consult format: for a value length: has already excluded" do
      spy = spy_format
      klass = permittable_class do
        permit_params(:create) { required :s, :string, length: 1..8, format: spy }
      end
      e = begin
        controller(klass, params: { s: "a" * 5_000 }).permitted_params
      rescue described_class::InvalidParameters => e
        e
      end
      expect(e.details).to eq([{ param: "s", code: "length" }])
      expect(spy.consulted?).to be(false)
    end

    it "still consults format: for a value within the length bound" do
      spy = spy_format
      klass = permittable_class do
        permit_params(:create) { required :s, :string, length: 1..8, format: spy }
      end
      e = begin
        controller(klass, params: { s: "AB" }).permitted_params
      rescue described_class::InvalidParameters => e
        e
      end
      expect(e.details).to eq([{ param: "s", code: "format" }])
      expect(spy.consulted?).to be(true)
    end

    it "reports length before in: and validate:, and leaves each of them working alone" do
      decl = proc do
        permit_params(:create) do
          optional :a, :string, length: 1..3, in: %w[hello]
          optional :b, :string, length: 1..3, validate: ->(_v) { raise "must not run" }
        end
      end
      expect(violations_for({ a: "hello" }, &decl).details).to eq([{ param: "a", code: "length" }])
      expect(violations_for({ b: "toolong" }, &decl).details).to eq([{ param: "b", code: "length" }])
      expect(violations_for({ a: "no" }, &decl).details).to eq([{ param: "a", code: "inclusion" }])
    end

    it "leaves a field with no length: bound checking format: as before" do
      decl = proc { permit_params(:create) { required :s, :string, format: /\A[a-z]+\z/ } }
      expect(violations_for({ s: "AB" }, &decl).details).to eq([{ param: "s", code: "format" }])
    end

    it "scans a UTF-8 String's encoding only once per cast, for a non-:string type" do
      # A shared counter, not an instance variable on the string itself: the
      # walker copies a request's String before Coercion.cast ever sees it
      # (permittable_own, so the result never aliases the caller's params),
      # and `dup` makes a new instance with its own ivars — so counting on
      # the ORIGINAL object would show zero calls no matter how many times
      # the (correctly, once-scanned) copy was checked. The invariant this
      # pins is Coercion.cast's own: the value IS already the text a
      # non-:string type parses from, so validity need be scanned once, not
      # once directly and once more inside utf8_text for the same object —
      # regardless of which object identity ends up doing the scanning.
      calls = []
      counting_string = Class.new(String) do
        define_method(:valid_encoding?) do
          calls << object_id
          super()
        end
      end
      value = counting_string.new("12")
      result = permit({ n: value }) { permit_params(:create) { required :n, :integer } }
      expect(result[:n]).to eq(12)
      expect(calls.length).to eq(1)
    end
  end

  describe "message: (custom error messages)" do
    it "rejects a message that is neither a String nor a code => String Hash" do
      expect { permittable_class { permit_params(:create) { required :a, :string, message: :nope } } }
        .to raise_error(ArgumentError, /:message for field :a must be a String or a Hash of violation code => String/)
      expect { permittable_class { permit_params(:create) { required :a, :string, message: { format: :nope } } } }
        .to raise_error(ArgumentError, /:message for field :a/)
      expect { permittable_class { permit_params(:create) { required :a, :string, message: {} } } }
        .to raise_error(ArgumentError, /:message for field :a/)
    end

    it "a String message covers every violation code on the field, and replaces (code) in the summary" do
      decl = proc { permit_params(:create) { required :email, :string, format: /@/, message: "must be a valid email" } }

      e = violations_for({ email: "nope" }, &decl)
      expect(e.details).to eq([{ param: "email", code: "format", message: "must be a valid email" }])
      expect(e.message).to eq("Invalid parameters: email must be a valid email")

      expect(violations_for({}, &decl).details)
        .to eq([{ param: "email", code: "missing", message: "must be a valid email" }])
    end

    it "a Hash message resolves per code — codes without an entry keep the bare shape" do
      decl = proc do
        permit_params(:create) do
          required :email, :string, format: /@/, message: { missing: "is required", format: "must be a valid email" }
        end
      end
      expect(violations_for({}, &decl).details).to eq([{ param: "email", code: "missing", message: "is required" }])
      expect(violations_for({ email: "nope" }, &decl).details)
        .to eq([{ param: "email", code: "format", message: "must be a valid email" }])

      e = violations_for({ email: ["x@y"] }, &decl) # invalid_type has no entry
      expect(e.details).to eq([{ param: "email", code: "invalid_type" }])
      expect(e.message).to eq("Invalid parameters: email (invalid_type)")

      string_keys = proc { permit_params(:create) { required :a, :string, message: { "missing" => "is required" } } }
      expect(violations_for({}, &string_keys).details).to eq([{ param: "a", code: "missing", message: "is required" }])
    end

    it "matches a Symbol code returned by a custom validate:" do
      decl = proc do
        permit_params(:create) do
          required :n, :integer, validate: ->(v) { v.even? || :must_be_even }, message: { must_be_even: "must be an even number" }
        end
      end
      expect(violations_for({ n: "3" }, &decl).details)
        .to eq([{ param: "n", code: "must_be_even", message: "must be an even number" }])
    end

    it "applies an array's message to violations on the array and on its elements" do
      decl = proc { permit_params(:create) { array :ages, of: :integer, length: 1..2, message: "must be one or two whole numbers" } }
      expect(violations_for({ ages: [] }, &decl).details)
        .to eq([{ param: "ages", code: "length", message: "must be one or two whole numbers" }])
      expect(violations_for({ ages: ["x"] }, &decl).details)
        .to eq([{ param: "ages[0]", code: "invalid_type", message: "must be one or two whole numbers" }])
    end

    it "nested fields resolve their own message, independent of the parent's" do
      decl = proc do
        permit_params(:create) do
          required :address, message: "must be an object" do
            required :zip, :string, format: /\A\d{5}\z/, message: { format: "must be five digits" }
          end
        end
      end
      expect(violations_for({ address: "nope" }, &decl).details)
        .to eq([{ param: "address", code: "invalid_type", message: "must be an object" }])
      expect(violations_for({ address: { zip: "abc" } }, &decl).details)
        .to eq([{ param: "address.zip", code: "format", message: "must be five digits" }])
    end

    it "violate! carries an optional message: into the detail" do
      e = violations_for({ a: "x" }) do
        permit_params(:create) do
          required :a, :string
          finalize do |p|
            violate!("a", :conflict, message: "cannot be combined with b")
            p
          end
        end
      end
      expect(e.details).to eq([{ param: "a", code: "conflict", message: "cannot be combined with b" }])
      expect(e.message).to eq("Invalid parameters: a cannot be combined with b")
    end

    it "flows into the rendered error envelope" do
      klass = permittable_class { permit_params(:create) { required :name, :string, message: { missing: "is required" } } }
      c = controller(klass, params: {})
      begin
        c.permitted_params
      rescue described_class::InvalidParameters => e
        c.render_invalid_parameters(e)
      end
      expect(c.rendered[:json][:error][:message]).to eq("Invalid parameters: name is required")
      expect(c.rendered[:json][:error][:details]).to eq([{ param: "name", code: "missing", message: "is required" }])
    end
  end

  describe "absence, defaults, and required" do
    let(:decl) do
      proc do
        permit_params(:create) do
          required :name, :string
          optional :plan, :string, default: "free"
          optional :note, :string
        end
      end
    end

    it "applies defaults when the key is missing, nil, or empty" do
      expect(permit({ name: "a" }, &decl)[:plan]).to eq("free")
      expect(permit({ name: "a", plan: nil }, &decl)[:plan]).to eq("free")
      expect(permit({ name: "a", plan: "" }, &decl)[:plan]).to eq("free")
    end

    it "OMITS absent optional fields (partial updates never nil-out columns)" do
      result = permit({ name: "a" }, &decl)
      expect(result.key?("note")).to be(false)
      expect(result.to_h).to eq("name" => "a", "plan" => "free")
    end

    it "flags a missing / nil / empty required field" do
      expect(violations_for({}, &decl).details).to eq([{ param: "name", code: "missing" }])
      expect(violations_for({ name: "" }, &decl).details).to eq([{ param: "name", code: "missing" }])
    end

    it "treats boolean false as PRESENT" do
      result = permit({ ok: false }) { permit_params(:create) { required :ok, :boolean } }
      expect(result[:ok]).to be(false)
    end

    it "hands each request its own copy of a mutable default:" do
      klass = permittable_class do
        permit_params(:create) do
          array :tags, of: :string, default: ["a"]
          optional :plan, :string, default: "free"
          optional :meta, :json, default: { "k" => "v" }
        end
      end
      first = controller(klass).permitted_params
      first[:tags] << "leak"
      first[:plan] << "!"
      first[:meta]["leak"] = true

      second = controller(klass).permitted_params
      expect(second[:tags]).to eq(["a"])
      expect(second[:plan]).to eq("free")
      expect(second[:meta].to_h).to eq("k" => "v")
      expect(second[:tags]).not_to be(first[:tags])
    end

    it "freezes its own copy of an authored value, never the caller's object" do
      authored = ["a"]
      klass = permittable_class { permit_params(:create) { array :tags, of: :string, default: authored } }
      stored = klass.permittable_contracts.last[:fields].first[:default]

      expect(stored).to be_frozen
      expect(stored).not_to be(authored)
      expect(authored).not_to be_frozen
    end

    it "delivers a default: in the normalized form it was validated in" do
      result = permit({}) do
        permit_params(:create) { optional :plan, :string, normalize: :squish, default: "  free  " }
      end
      expect(result[:plan]).to eq("free")
    end

    it "delivers a default: cast, exactly as a request sending the same value would get it" do
      decl = proc do
        permit_params(:create) do
          optional :age, :integer, default: "18"
          optional :opt_in, :boolean, default: "false"
          optional :price, :decimal, default: 1.5
          optional :day, :date, default: "2026-01-05"
          array :ids, of: :integer, default: %w[1 2]
          array :items, default: [{ "sku" => "a", "qty" => "2" }] do
            required :sku, :string
            optional :qty, :integer
          end
        end
      end
      defaulted = permit({}, &decl)
      sent = permit({ age: "18", opt_in: "false", price: 1.5, day: "2026-01-05", ids: %w[1 2],
                      items: [{ sku: "a", qty: "2" }] }, &decl)

      expect(defaulted[:age]).to eq(18)
      expect(defaulted[:opt_in]).to be(false)
      expect(defaulted[:price]).to be_a(BigDecimal).and eq(BigDecimal("1.5"))
      expect(defaulted[:day]).to eq(Date.new(2026, 1, 5))
      expect(defaulted[:ids]).to eq([1, 2])
      expect(defaulted[:items].map(&:to_h)).to eq([{ "sku" => "a", "qty" => 2 }])
      expect(defaulted).to eq(sent)
    end

    it "renders a BigDecimal default: for :string in plain notation, not cast_string's generic scientific to_s" do
      klass = permittable_class { permit_params(:create) { optional :price, :string, default: BigDecimal("1.5") } }
      expect(controller(klass).permitted_params[:price]).to eq("1.5")
    end

    it "hands out a transform: field's default: exactly as authored — master's documented behaviour — " \
       "while a field with no transform: still gets it cast" do
      klass = permittable_class do
        permit_params(:create) do
          optional :limit,     :string, default: 25
          optional :page_size, :string, transform: ->(v) { v.to_i }, default: 25
          optional :expires,   :datetime, default: "2026-01-05"
          optional :on,        :datetime, transform: ->(t) { t.to_date }, default: Date.new(2026, 1, 5)
          array    :counts,    of: :string, default: [1, 2]
          array    :ids,       of: :string, transform: ->(a) { a.map(&:to_i) }, default: [1, 2]
        end
      end
      result = controller(klass).permitted_params

      expect(result[:limit]).to eql("25")
      expect(result[:page_size]).to eql(25)
      expect(result[:expires]).to eq(Time.utc(2026, 1, 5)).and be_a(Time)
      expect(result[:on]).to eq(Date.new(2026, 1, 5)).and be_a(Date)
      expect(result[:counts]).to eq(%w[1 2])
      expect(result[:ids]).to eq([1, 2])
    end

    it "reads a block array's default: with the request walker, at every depth" do
      klass = permittable_class do
        permit_params(:create) do
          array :items, default: [{ "sku" => "a", "note" => "", "extra" => 1,
                                    "dims" => { "w" => "3" }, "tags" => %w[1 2] }] do
            required :sku, :string
            optional :note, :string, nullable: true
            optional :qty, :integer, default: 1
            optional(:dims) { optional :w, :integer }
            array :tags, of: :integer
          end
        end
      end
      defaulted = controller(klass).permitted_params
      sent = controller(klass, params: { items: [{ sku: "a", note: "", extra: 1, dims: { w: "3" }, tags: %w[1 2] }] })
             .permitted_params

      expect(defaulted[:items]).to eq([{ "sku" => "a", "note" => nil, "qty" => 1, "dims" => { "w" => 3 }, "tags" => [1, 2] }])
      expect(defaulted).to eq(sent)
    end

    it "runs an array's own validate: over its authored default:, as a request's array gets it" do
      expect do
        permittable_class do
          permit_params(:create) { array :ids, of: :integer, validate: ->(v) { v.uniq == v || :duplicates }, default: %w[1 1] }
        end
      end.to raise_error(ArgumentError, /:default for array :ids violates its own contract: ids \(duplicates\)/)
    end

    it "never runs an app's transform: over a default:, at class load or on the way out" do
      calls = []
      klass = permittable_class do
        permit_params(:create) do
          optional :plan, :string, default: "free", transform: ->(v) { (calls << :plan) && v.upcase }
          array :items, default: [{ "sku" => "a" }], transform: ->(v) { (calls << :items) && v } do
            required :sku, :string, transform: ->(v) { (calls << :sku) && v.upcase }
          end
        end
      end
      result = controller(klass).permitted_params

      expect(result[:plan]).to eq("free")
      expect(result[:items].map(&:to_h)).to eq([{ "sku" => "a" }])
      expect(calls).to be_empty
    end

    %i[default example].each do |opt|
      it "lets an array's validate: see its sub-fields' transforms in an #{opt}: although the array has a transform: of its own" do
        klass = permittable_class do
          permit_params(:create) do
            array :items, opt => [{ "tags" => "a,b" }], transform: ->(a) { a.size },
                          validate: ->(a) { a.all? { |i| i[:tags].is_a?(Array) } } do
              optional :tags, :string, transform: ->(s) { s.split(",") }
            end
          end
        end
        field = klass.permittable_contracts.last[:fields].first

        # Stored exactly as authored: the array's own transform: is under it.
        expect(field[opt]).to eq([{ "tags" => "a,b" }])
        # The request this validates is accepted, so the contract is not contradictory.
        expect(controller(klass, params: { items: [{ tags: "a,b" }] }).permitted_params[:items]).to eq(1)
      end

      it "still refuses a #{opt}: whose sub-field-transformed value the array's validate: rejects, array transform: or not" do
        expect do
          permittable_class do
            permit_params(:create) do
              array :items, opt => [{ "tags" => "a" }], transform: ->(a) { a.size },
                            validate: ->(a) { a.all? { |i| i[:tags].size == 2 } } do
                optional :tags, :string, transform: ->(s) { s.split(",") }
              end
            end
          end
        end.to raise_error(ArgumentError, /:#{opt} for array :items violates its own contract: items \(invalid\)/)
      end
    end

    it "gives a nested array's validate: its own sub-fields' transforms, and the outer validate: the nested array's transformed result" do
      build = lambda do |rows|
        permittable_class do
          permit_params(:create) do
            array :orders, default: [{ "rows" => rows }], transform: ->(a) { a.size },
                           validate: ->(a) { a.all? { |o| o[:rows] == 2 } } do
              array :rows, transform: ->(r) { r.sum { |x| x[:n] } * 2 },
                           validate: ->(r) { r.all? { |x| x[:n].is_a?(Integer) } } do
                optional :n, :integer, transform: ->(n) { n }
              end
            end
          end
        end
      end

      expect(build.call([{ "n" => "1" }]).permittable_contracts.last[:fields].first[:default])
        .to eq([{ "rows" => [{ "n" => "1" }] }])
      expect { build.call([{ "n" => "2" }]) }.to raise_error(ArgumentError, /:default for array :orders violates its own contract/)
    end

    it "runs a transform: under a transforming array's default: only where an array's validate: above it reads the result" do
      calls = []
      klass = permittable_class do
        permit_params(:create) do
          # `:a` shares the array with a validate: but sits on a sibling branch of it: nothing reads its output.
          array :items, default: [{ "a" => "x", "b" => [{ "c" => 1 }] }], transform: ->(a) { a } do
            optional :a, :string, transform: ->(s) { (calls << :a) && raise("boom at class load: #{s}") }
            array :b, validate: ->(arr) { arr.all? { |i| i[:c] == 1 } } do
              optional :c, :integer, transform: ->(c) { (calls << :c) && c }
            end
          end
        end
      end

      expect(klass.permittable_contracts.last[:fields].first[:default]).to eq([{ "a" => "x", "b" => [{ "c" => 1 }] }])
      # `:c` is under :b's validate:, so it runs; `:a` and the array's own transform: never do.
      expect(calls).to eq([:c])
    end

    it "runs a transform: for a validate: two levels above it, through a nested hash, and still checks what it returns" do
      build = lambda do |tags|
        permittable_class do
          permit_params(:create) do
            array :items, example: [{ "h" => { "tags" => tags } }], transform: ->(a) { a.size },
                          validate: ->(a) { a.all? { |i| i[:h][:tags] == %w[a b] } } do
              optional :h do
                optional :tags, :string, transform: ->(s) { s.split(",") }
              end
            end
          end
        end
      end

      expect(build.call("a,b").permittable_contracts.last[:fields].first[:example]).to eq([{ "h" => { "tags" => "a,b" } }])
      # The split really happens: "a,c" splits to an Array the validate: refuses.
      expect { build.call("a,c") }.to raise_error(ArgumentError, /:example for array :items violates its own contract/)
    end

    it "runs a sub-field's own transform: over an array default:, matching an equivalent explicit request" do
      klass = permittable_class do
        permit_params(:create) do
          array :line_items, default: [{ "price" => "10.00" }] do
            optional :price, :decimal, transform: ->(v) { v * 100 }
          end
        end
      end
      defaulted = controller(klass).permitted_params
      sent = controller(klass, params: { line_items: [{ price: "10.00" }] }).permitted_params

      expect(defaulted[:line_items].map(&:to_h)).to eq([{ "price" => BigDecimal("1000") }])
      expect(defaulted).to eq(sent)
    end

    it "casts an authored example: the same way, so docs publish the value a request would carry" do
      klass = permittable_class do
        permit_params(:create) do
          optional :age, :integer, example: "21"
          array :ids, of: :integer, example: %w[3]
        end
      end
      fields = klass.permittable_contracts.last[:fields]
      expect(fields.map { |f| f[:example] }).to eq([21, [3]])
    end

    it "casts an example: under transform: too, which a default: is not, since no example reaches the action" do
      klass = permittable_class do
        permit_params(:create) do
          optional :age,   :integer, example: "18", transform: ->(v) { v * 12 }
          optional :ok,    :boolean, example: "true", transform: ->(v) { v ? 1 : 0 }
          array    :ids,   of: :integer, example: %w[3], transform: ->(a) { a.sum }
          optional :limit, :integer, example: "25", default: "25", transform: ->(v) { v * 2 }
        end
      end
      fields = klass.permittable_contracts.last[:fields]
      expect(fields.map { |f| f[:example] }).to eq([18, true, [3], 25])
      expect(fields.last[:default]).to eq("25")

      properties = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]
      expect(properties.transform_values { |schema| schema["examples"] })
        .to eq("age" => [18], "ok" => [true], "ids" => [[3]], "limit" => [25])
    end

    it "reads a block array's example: with no transform: at any depth, though its default: runs sub-field ones" do
      sent = [{ "price" => "9.99", "tags" => "gift,red", "dims" => { "w" => "3" } }]
      klass = permittable_class do
        permit_params(:create) do
          array :line_items, example: sent, default: sent do
            required :price, :decimal, transform: ->(d) { (d * 100).to_i }
            optional :tags,  :string,  transform: ->(s) { s.split(",") }
            optional(:dims) { optional :w, :integer, transform: ->(w) { w * 10 } }
          end
        end
      end
      received = [{ "price" => 999, "tags" => %w[gift red], "dims" => { "w" => 30 } }]

      published = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]["line_items"]["examples"]
      expect(published).to eq([[{ "price" => 9.99, "tags" => "gift,red", "dims" => { "w" => 3 } }]])
      # The published example is a request the server accepts, as authored.
      expect(controller(klass, params: { line_items: published.first }).permitted_params[:line_items]).to eq(received)
      # The default is what the action receives, so its sub-field transforms still run.
      expect(controller(klass).permitted_params[:line_items]).to eq(received)
    end

    it "validates a block array's example: as a request would, with sub-field transforms run, yet stores it as sent" do
      sent = [{ "tags" => "a,b" }]
      klass = permittable_class do
        permit_params(:create) do
          # Both checks need what the action receives: the Array a request's `tags` becomes.
          array :items, example: sent, validate: ->(a) { a.all? { |i| i[:tags].is_a?(Array) && i[:tags].fetch(0) } } do
            optional :tags, :string, transform: ->(s) { s.split(",") }
          end
        end
      end
      published = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]["items"]["examples"]
      expect(published).to eq([sent])
      expect(controller(klass, params: { items: sent }).permitted_params[:items]).to eq([{ "tags" => %w[a b] }])
    end

    it "stores and publishes an example: written with date parts as the date it spells, not as an absent sub-field's default" do
      parts = { "on(1i)" => "2026", "on(2i)" => "10", "on(3i)" => "17" }
      time_parts = parts.merge("at(1i)" => "2026", "at(2i)" => "10", "at(3i)" => "17", "at(4i)" => "9", "at(5i)" => "30")
      klass = permittable_class do
        permit_params(:create) do
          array :items, example: [parts] do
            optional :on, :date, default: Date.new(2000, 1, 1)
          end
          array :stamps, example: [time_parts] do
            optional :at, :datetime, default: "2000-01-01T00:00:00Z"
          end
          array :nested, example: [{ "meta" => parts }] do
            optional(:meta) { optional :on, :date, default: Date.new(2000, 1, 1) }
          end
        end
      end
      examples = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"].transform_values { |s| s["examples"] }
      expect(examples["items"]).to eq([[{ "on" => "2026-10-17" }]])
      expect(examples["stamps"].first.first["at"]).to start_with("2026-10-17T09:30:00")
      expect(examples["nested"]).to eq([[{ "meta" => { "on" => "2026-10-17" } }]])
    end

    it "runs no sub-field transform: over an example: at class load when no container validate: consumes it" do
      boom = ->(_) { raise "no database at class load" }
      sent = [{ "id" => "1", "meta" => { "tag" => "t" }, "rows" => [{ "n" => "2" }] }]
      klass = permittable_class do
        permit_params(:create) do
          array :items, example: sent do
            optional :id, :string, transform: boom
            optional(:meta) { optional :tag, :string, transform: boom }
            array(:rows) { optional :n, :integer, transform: boom }
          end
        end
      end
      published = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]["items"]["examples"]
      expect(published).to eq([[{ "id" => "1", "meta" => { "tag" => "t" }, "rows" => [{ "n" => 2 }] }]])
    end

    it "validates an example: with sub-field transforms run when only a nested array's validate: consumes them" do
      sent = [{ "meta" => { "rows" => [{ "tags" => "a,b" }] } }]
      klass = permittable_class do
        permit_params(:create) do
          array :items, example: sent do
            optional(:meta) do
              array :rows, validate: ->(a) { a.all? { |r| r[:tags].is_a?(Array) } } do
                optional :tags, :string, transform: ->(s) { s.split(",") }
              end
            end
          end
        end
      end
      expect(klass.permittable_contracts.last[:fields].first[:example]).to eq(sent)
    end

    it "stores a block array's example: without the sub-field defaults a request would fill in, at any depth" do
      klass = permittable_class do
        permit_params(:create) do
          array :items, example: [{ "name" => "x", "dims" => {} }],
                        validate: ->(a) { a.all? { |i| i[:cents] == 0 && i[:dims][:w] == 1 } } do
            optional :name,  :string
            optional :cents, :integer, default: 0, transform: ->(i) { i * 100 }
            optional(:dims) { optional :w, :integer, default: 1 }
          end
        end
      end
      published = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]["items"]["examples"]
      expect(published).to eq([[{ "name" => "x", "dims" => {} }]])
    end

    it "hands out a default: with nothing frozen inside it, however deep" do
      klass = permittable_class do
        permit_params(:create) do
          array :tags, of: :string, default: ["a"]
          optional :meta, :json, default: { "k" => "v", "list" => ["x"], "deep" => { "d" => "e" } }
          array :items, default: [{ "sku" => "a" }] do
            required :sku, :string
          end
        end
      end
      first = controller(klass).permitted_params
      expect { first[:tags].first << "!" }.not_to raise_error
      expect { first[:meta]["k"] << "!" }.not_to raise_error
      expect { first[:meta]["list"] << "y" }.not_to raise_error
      expect { first[:meta]["deep"]["d"] << "!" }.not_to raise_error
      expect { first[:items].first["sku"] << "!" }.not_to raise_error

      second = controller(klass).permitted_params
      expect(second[:tags]).to eq(["a"])
      expect(second[:meta].to_h).to eq("k" => "v", "list" => ["x"], "deep" => { "d" => "e" })
      expect(second[:items].map(&:to_h)).to eq([{ "sku" => "a" }])
    end
  end

  describe "the result never aliases the request's own strings" do
    it "copies a String value, so mutating the result leaves params untouched" do
      params = { name: +"bob", tags: [+"a"], meta: { "note" => +"n" } }
      result = permit(params) do
        permit_params(:create) do
          required :name, :string
          array :tags, of: :string
          optional :meta, :json
        end
      end
      result[:name] << "!"
      result[:tags].first << "!"
      result[:meta]["note"] << "!"

      expect(params).to eq(name: "bob", tags: ["a"], meta: { "note" => "n" })
    end

    it "hands transform: a copy, so a mutating transform cannot rewrite params" do
      params = { name: +"  bob  " }
      result = permit(params) { permit_params(:create) { required :name, :string, transform: ->(v) { v.strip! || v } } }

      expect(result[:name]).to eq("bob")
      expect(params[:name]).to eq("  bob  ")
    end

    it "hands normalize: a copy too, whether params is a Hash or ActionController::Parameters" do
      decl = proc { permit_params(:create) { required :name, :string, normalize: ->(v) { v.strip! || v } } }

      hash = { name: +"  bob  " }
      expect(permit(hash, &decl)[:name]).to eq("bob")
      expect(hash[:name]).to eq("  bob  ")

      params = ActionController::Parameters.new(name: +"  bob  ")
      expect(permit_parameters(params, &decl)[:name]).to eq("bob")
      expect(params[:name]).to eq("  bob  ")
    end

    it "copies from ActionController::Parameters as from a Hash" do
      params = ActionController::Parameters.new(name: +"bob", tags: [+"a"], meta: { "note" => +"n" })
      result = permit_parameters(params) do
        permit_params(:create) do
          required :name, :string
          array :tags, of: :string
          optional :meta, :json
        end
      end
      result[:name] << "!"
      result[:tags].first << "!"
      result[:meta]["note"] << "!"

      expect(params.to_unsafe_h).to eq("name" => "bob", "tags" => ["a"], "meta" => { "note" => "n" })
    end

    it "copies a :json value only once it is within its bounds, so a rejected payload is never copied" do
      copies = 0
      leaf = Object.new
      leaf.define_singleton_method(:dup) { (copies += 1) && self }
      decl = proc { permit_params(:create) { optional :meta, :json, length: 0..1 } }

      expect(violations_for({ meta: { "a" => leaf, "b" => 1 } }, &decl).details)
        .to eq([{ param: "meta", code: "length" }])
      expect(copies).to eq(0)

      permit({ meta: { "a" => leaf } }, &decl)
      expect(copies).to eq(1)
    end
  end

  describe "nullable:" do
    let(:decl) do
      proc do
        permit_params(:create) do
          optional :nickname, :string, nullable: true
          optional :plan, :string, in: %w[free pro], default: "free", nullable: true
          optional :age, :integer, in: 18..120, nullable: true
          optional :note, :string
        end
      end
    end

    it "yields an explicit nil when the key is present and empty" do
      result = permit({ nickname: nil }, &decl)
      expect(result.key?("nickname")).to be(true)
      expect(result["nickname"]).to be_nil
    end

    it "treats a present empty string as an explicit null too (the form-encoded convention)" do
      expect(permit({ nickname: "" }, &decl).fetch("nickname")).to be_nil
    end

    it "still OMITS the field when the key is absent" do
      expect(permit({}, &decl).key?("nickname")).to be(false)
    end

    it "prefers an explicit null over the field's default (the PATCH fix)" do
      expect(permit({ plan: nil }, &decl).fetch("plan")).to be_nil
      expect(permit({}, &decl)["plan"]).to eq("free")
    end

    it "skips in:/format:/length:/validate: for an explicit null" do
      expect(permit({ age: nil }, &decl).fetch("age")).to be_nil
      expect(permit({ plan: nil }, &decl).fetch("plan")).to be_nil
    end

    it "does not apply transform: to an explicit null" do
      result = permit({ tag: nil }) do
        permit_params(:create) { optional :tag, :string, nullable: true, transform: ->(v) { v.upcase } }
      end
      expect(result.fetch("tag")).to be_nil
    end

    it "leaves non-nullable fields absent-as-before" do
      expect(permit({ note: nil }, &decl).key?("note")).to be(false)
    end

    it "still violates `missing` for a required nullable field whose key is absent" do
      expect(violations_for({}) { permit_params(:create) { required :a, :string, nullable: true } }.details)
        .to eq([{ param: "a", code: "missing" }])
    end

    it "accepts an explicit null for a required nullable field (presence stated, value null)" do
      result = permit({ a: nil }) { permit_params(:create) { required :a, :string, nullable: true } }
      expect(result.fetch("a")).to be_nil
    end

    it "allows default: nil only on a nullable field (absent means clear — PUT semantics)" do
      result = permit({}) { permit_params(:create) { optional :a, :string, nullable: true, default: nil } }
      expect(result.fetch("a")).to be_nil

      expect { permittable_class { permit_params(:create) { optional :a, :string, default: nil } } }
        .to raise_error(ArgumentError, /:default for field :a is nil but the field is not nullable/)
    end

    it "stores a default that reads as absent as the explicit nil a request sending it gets" do
      decl = proc do
        permit_params(:create) do
          optional :nickname, :string, nullable: true, default: ""
          optional :bio, :string, nullable: true, normalize: :strip, default: "   "
          optional :slug, :string, default: ""
        end
      end
      sent = { nickname: "", bio: "   " }
      expect(permit({}, &decl).fetch("nickname")).to be_nil
      expect(permit({}, &decl).fetch("bio")).to be_nil
      expect(permit(sent, &decl).values_at("nickname", "bio")).to eq([nil, nil])
      # not nullable: a request sending "" is absent too, so it gets the default "" as before
      expect(permit({}, &decl).fetch("slug")).to eq("")
    end

    it "nulls a whole nested block, distinctly from an empty hash" do
      decl = proc do
        permit_params(:create) do
          optional :address, nullable: true do
            required :city, :string
          end
        end
      end
      expect(permit({ address: nil }, &decl).fetch("address")).to be_nil
      expect(violations_for({ address: {} }, &decl).details).to eq([{ param: "address.city", code: "missing" }])
    end

    it "nulls a whole array, distinctly from an empty array" do
      decl = proc { permit_params(:create) { array :tags, of: :string, nullable: true, length: 1..3 } }
      expect(permit({ tags: nil }, &decl).fetch("tags")).to be_nil
      expect(violations_for({ tags: [] }, &decl).details).to eq([{ param: "tags", code: "length" }])
    end

    it "does not make an array's ELEMENTS nullable" do
      violations = violations_for({ tags: [nil] }) do
        permit_params(:create) { array :tags, of: :string, nullable: true }
      end
      expect(violations.details).to eq([{ param: "tags[0]", code: "invalid_type" }])
    end

    it "carries nullable: into the frozen rule so exporters can read it" do
      klass = permittable_class(&decl)
      field = klass.permit_rule_for("create")[:fields].first
      expect(field[:nullable]).to be(true)
    end
  end

  describe "root:" do
    let(:decl) { proc { permit_params(:create, root: :user) { required :name, :string } } }

    it "unwraps the root key and prefixes violation paths with it" do
      expect(permit({ user: { name: "Jo" }, other: "ignored" }, &decl)[:name]).to eq("Jo")
      expect(violations_for({ user: {} }, &decl).details).to eq([{ param: "user.name", code: "missing" }])
    end

    it "raises with status :bad_request when the root key is missing or not a hash" do
      e = violations_for({}, &decl)
      expect(e.status).to eq(:bad_request)
      expect(e.details).to eq([{ param: "user", code: "missing" }])

      expect(violations_for({ user: "nope" }, &decl).status).to eq(:bad_request)
    end

    it "says `missing` only when the root really is absent" do
      [{}, { user: nil }, { user: "" }].each do |params|
        expect(violations_for(params, &decl).details)
          .to eq([{ param: "user", code: "missing" }]), "for #{params.inspect}"
      end
    end

    it "says `invalid_type` for a root the client DID send with the wrong shape" do
      [{ user: "bob" }, { user: [] }, { user: 3 }, { user: false }].each do |params|
        e = violations_for(params, &decl)
        expect(e.details).to eq([{ param: "user", code: "invalid_type" }]), "for #{params.inspect}"
        # Still a malformed envelope, so still a 400.
        expect(e.status).to eq(:bad_request)
      end
    end
  end

  describe "unknown:" do
    it "ignores undeclared keys by default" do
      result = permit({ name: "a", extra: "x" }) { permit_params(:create) { required :name, :string } }
      expect(result.to_h).to eq("name" => "a")
    end

    it "flags undeclared keys with unknown: :error, skipping routing keys at the top level" do
      e = violations_for({ name: "a", extra: "x", controller: "users", action: "create", format: "json" }) do
        permit_params(:create, unknown: :error) { required :name, :string }
      end
      expect(e.details).to eq([{ param: "extra", code: "unknown" }])
    end

    it "skips the form bookkeeping keys Rails merges into a POST, flagging only the real stray" do
      e = violations_for({ name: "a", extra: "x", authenticity_token: "tok",
                           _method: "patch", utf8: "✓", commit: "Save" }) do
        permit_params(:create, unknown: :error) { required :name, :string }
      end
      expect(e.details).to eq([{ param: "extra", code: "unknown" }])
    end

    it "skips `button`, the name f.button and button_tag give the submitter, as it skips f.submit's `commit`" do
      # <button name="button" type="submit"> with no value attribute submits
      # `button=`, an empty String.
      ["", "Search"].each do |value|
        result = permit({ q: "shoes", button: value }) do
          permit_params(:create, unknown: :error) { optional :q, :string }
        end
        expect(result.to_h).to eq("q" => "shoes"), "for button: #{value.inspect}"
      end
    end

    # A browser submitting through <input type="image"> posts the click point
    # as `x` and `y`, or `<name>.x` and `<name>.y` when the input is named:
    # Rack keeps those dotted keys literally, at the top level.
    describe "the click point an image submit sends" do
      let(:strict) { proc { permit_params(:create, unknown: :error) { optional :q, :string } } }

      it "skips `x` and `y` when both are digits, and `<name>.x` and `<name>.y` likewise" do
        [{ x: "12", y: "7" }, { x: "0", y: "0" }, { 'save.x': "12", 'save.y': "7" },
         { 'enregistrer é.x': "12", 'enregistrer é.y': "7" }].each do |point|
          result = permit({ q: "shoes", **point }, &strict)
          expect(result.to_h).to eq("q" => "shoes"), "for #{point.inspect}"
        end
      end

      it "flags a lone `x` or `y`, which is no click point but a stray key" do
        [{ x: "12" }, { y: "7" }, { 'save.x': "12" }, { 'save.y': "7" }, { 'save.x': "12", 'other.y': "7" }].each do |point|
          e = violations_for({ q: "shoes", **point }, &strict)
          expect(e.details).to eq(point.keys.map { |key| { param: key.to_s, code: "unknown" } }), "for #{point.inspect}"
        end
      end

      it "flags a pair that is not two non-negative integer Strings" do
        [{ x: "abc", y: "7" }, { x: "12", y: "" }, { x: "-1", y: "7" }, { x: "1.5", y: "7" }, { x: "12", y: " 7" },
         { x: 12, y: 7 }, { x: ["12"], y: "7" }, { x: "12\xFF", y: "7" }].each do |point|
          e = violations_for({ q: "shoes", **point }, &strict)
          expect(e.details).to eq(point.keys.map { |key| { param: key.to_s, code: "unknown" } }), "for #{point.inspect}"
        end
      end

      # Keys are client-sent bytes, so the pair is matched by bytes: a name
      # that is invalid UTF-8 must not raise, and one in another encoding is
      # just an undeclared key.
      it "reads the keys by bytes: an invalid-UTF-8 name is exempt and a binary pair too, without raising" do
        [["a\xFF.x", "a\xFF.y"], ["a\xFF.x".b, "a\xFF.y".b], ["x".b, "y".b]].each do |kx, ky|
          result = permit({ "q" => "shoes", kx => "12", ky => "7" }, &strict)
          expect(result.to_h).to eq("q" => "shoes"), "for #{kx.inspect}"
        end
      end

      it "flags a UTF-16 `x` and `y`, which are not those names, without raising" do
        kx = "x".encode("UTF-16LE")
        ky = "y".encode("UTF-16LE")
        e = violations_for({ "q" => "shoes", kx => "12", ky => "7" }, &strict)
        expect(e.details.size).to eq(2)
        expect(e.details.map { |detail| detail[:code] }).to eq(%w[unknown unknown])
      end

      it "still validates a declared `x` or `y` like any other field" do
        declared = proc { permit_params(:create, unknown: :error) { optional :x, :integer } }
        expect(permit({ x: "12" }, &declared)[:x]).to eq(12)
        e = violations_for({ x: "abc", y: "7" }, &declared)
        expect(e.details).to eq([{ param: "x", code: "invalid_type" }, { param: "y", code: "unknown" }])

        both = proc {
          permit_params(:create, unknown: :error) do
            optional :x, :integer
            optional :y, :integer
          end
        }
        expect(permit({ x: "12", y: "7" }, &both).to_h).to eq("x" => 12, "y" => 7)
        expect(violations_for({ x: "abc", y: "7" }, &both).details).to eq([{ param: "x", code: "invalid_type" }])
      end

      it "is exempt at the top level only" do
        e = violations_for({ user: { name: "a", x: "12", y: "7" } }) do
          permit_params(:create, root: :user, unknown: :error) { required :name, :string }
        end
        expect(e.details).to eq([{ param: "user.x", code: "unknown" }, { param: "user.y", code: "unknown" }])
      end
    end

    it "still flags a form key smuggled inside a root (the exemption is top-level only)" do
      e = violations_for({ user: { name: "a", authenticity_token: "smuggled" } }) do
        permit_params(:create, root: :user, unknown: :error) { required :name, :string }
      end
      expect(e.details).to eq([{ param: "user.authenticity_token", code: "unknown" }])
    end

    it "does not pass the form keys through in monitor mode — only declared keys come back" do
      klass = permittable_class { permit_params(:create, mode: :monitor) { required :n, :integer } }
      passed = controller(klass, params: { n: "x", _method: "patch", controller: "users" }).permitted_params
      expect(passed.to_h).to eq("n" => "x")
    end

    it "flags undeclared keys inside root and nested hashes (routing keys are only top-level)" do
      e = violations_for({ user: { name: "a", controller: "smuggled" } }) do
        permit_params(:create, root: :user, unknown: :error) { required :name, :string }
      end
      expect(e.details).to eq([{ param: "user.controller", code: "unknown" }])
    end

    it "never sees the root's siblings: a rooted contract reads only its envelope, like require().permit()" do
      params = { user: { name: "a" }, address_attributes: { location: 1 } }
      strict = permittable_class { permit_params(:create, root: :user, unknown: :error) { required :name, :string } }
      c = controller(strict, params: params)
      expect(c.permitted_params.to_h).to eq("name" => "a")
      expect(c.permittable_violations).to eq([])

      # Monitor's pass-through is the unwrapped envelope, siblings dropped too.
      monitored = permittable_class { permit_params(:create, root: :user, mode: :monitor) { required :name, :integer } }
      expect(controller(monitored, params: params).permitted_params.to_h).to eq("name" => "a")
    end

    it "logs undeclared keys with unknown: :log" do
      klass = permittable_class { permit_params(:create, unknown: :log) { required :name, :string } }
      c = controller(klass, params: { name: "a", extra: "x" })
      messages = []
      logger = Object.new
      logger.define_singleton_method(:warn) { |msg| messages << msg }
      c.define_singleton_method(:logger) { logger }

      expect(c.permitted_params.to_h).to eq("name" => "a")
      expect(messages.join).to match(/unknown parameter\(s\) ignored.*extra/)
    end
  end

  describe "nested hashes and arrays" do
    it "accepts several top-level envelopes via a rootless contract with one nested block per key" do
      decl = proc do
        permit_params(:create, unknown: :error) do
          required :user do
            required :test_key, :integer
          end
          optional :address_attributes do
            required :location, :integer
          end
        end
      end
      params = { user: { test_key: "1" }, address_attributes: { location: "2" }, controller: "users", action: "create" }
      expect(permit(params, &decl).to_h).to eq("user" => { "test_key" => 1 }, "address_attributes" => { "location" => 2 })

      e = violations_for({ user: { test_key: "1" }, billing_attributes: { plan: "pro" } }, &decl)
      expect(e.details).to eq([{ param: "billing_attributes", code: "unknown" }])
    end

    it "validates nested fields with dotted violation paths" do
      decl = proc do
        permit_params(:create, root: :user) do
          required :name, :string
          optional :address do
            required :city, :string
            optional :zip,  :string, format: /\A\d{5}\z/
          end
        end
      end
      result = permit({ user: { name: "Jo", address: { city: "Hanoi", zip: "10000" } } }, &decl)
      expect(result[:address].to_h).to eq("city" => "Hanoi", "zip" => "10000")

      e = violations_for({ user: { name: "Jo", address: { zip: "1" } } }, &decl)
      expect(e.details).to contain_exactly({ param: "user.address.city", code: "missing" },
                                           { param: "user.address.zip", code: "format" })
    end

    it "rejects a non-hash where a nested hash is declared" do
      e = violations_for({ address: "nope" }) { permit_params(:create) { optional(:address) { required :city } } }
      expect(e.details).to eq([{ param: "address", code: "invalid_type" }])
    end

    it "casts array elements and pinpoints the failing index" do
      decl = proc { permit_params(:create) { array :ids, of: :integer } }
      expect(permit({ ids: %w[1 2 3] }, &decl)[:ids]).to eq([1, 2, 3])
      expect(violations_for({ ids: %w[1 x 3] }, &decl).details).to eq([{ param: "ids[1]", code: "invalid_type" }])
    end

    it "validates arrays of hashes via a block" do
      decl = proc do
        permit_params(:create) do
          array :items do
            required :sku, :string
            optional :qty, :integer, default: 1
          end
        end
      end
      result = permit({ items: [{ sku: "a" }, { sku: "b", qty: "3" }] }, &decl)
      expect(result[:items].map(&:to_h)).to eq([{ "sku" => "a", "qty" => 1 }, { "sku" => "b", "qty" => 3 }])

      e = violations_for({ items: [{ sku: "a" }, "nope"] }, &decl)
      expect(e.details).to eq([{ param: "items[1]", code: "invalid_type" }])
    end

    it "checks array length (element count), requiredness, non-array values, and defaults" do
      expect(violations_for({ tags: %w[a b c] }) { permit_params(:create) { array :tags, length: 0..2 } }
        .details.first).to eq({ param: "tags", code: "length" })
      expect(violations_for({}) { permit_params(:create) { array :tags, required: true } }
        .details).to eq([{ param: "tags", code: "missing" }])
      expect(violations_for({ tags: "solo" }) { permit_params(:create) { array :tags } }
        .details).to eq([{ param: "tags", code: "invalid_type" }])
      expect(permit({}) { permit_params(:create) { array :tags, default: [] } }[:tags]).to eq([])
    end

    it "runs validate: on the whole cast array" do
      decl = proc { permit_params(:create) { array :ids, of: :integer, validate: ->(v) { v.uniq == v || :duplicates } } }
      expect(violations_for({ ids: %w[1 1] }, &decl).details).to eq([{ param: "ids", code: "duplicates" }])
    end
  end

  describe ":json (free-form hashes)" do
    let(:decl) { proc { permit_params(:create) { optional :metadata, :json } } }

    it "passes an arbitrary nested hash through untouched" do
      payload = { "any" => { "deep" => [1, "two", true, nil] }, "n" => 3 }
      expect(permit({ metadata: payload }, &decl)[:metadata].to_h).to eq(payload)
    end

    it "accepts an empty hash as a value (only nil and \"\" are absent)" do
      expect(permit({ metadata: {} }, &decl)[:metadata].to_h).to eq({})
    end

    it "rejects anything that is not a hash" do
      [[], "x", 3, true].each do |value|
        expect(violations_for({ metadata: value }, &decl).details)
          .to eq([{ param: "metadata", code: "invalid_type" }]), "for #{value.inspect}"
      end
    end

    it "omits an absent field and honours default:" do
      expect(permit({}, &decl).key?("metadata")).to be(false)
      result = permit({}) { permit_params(:create) { optional :metadata, :json, default: { "seeded" => true } } }
      expect(result[:metadata]).to eq("seeded" => true)
    end

    it "violates missing when required and absent" do
      expect(violations_for({}) { permit_params(:create) { required :metadata, :json } }.details)
        .to eq([{ param: "metadata", code: "missing" }])
    end

    it "does NOT descend into the opaque hash for unknown-key checking" do
      result = permit({ metadata: { "undeclared" => 1 } }) do
        permit_params(:create, unknown: :error) { optional :metadata, :json }
      end
      expect(result[:metadata].to_h).to eq("undeclared" => 1)
    end

    it "bounds nesting with max_depth:, counting arrays as a level" do
      decl = proc { permit_params(:create) { optional :metadata, :json, max_depth: 2 } }
      expect(permit({ metadata: { "a" => { "b" => 1 } } }, &decl)[:metadata]).to be_a(Hash)
      expect(permit({ metadata: { "a" => [1, 2] } }, &decl)[:metadata]).to be_a(Hash)
      expect(violations_for({ metadata: { "a" => { "b" => { "c" => 1 } } } }, &decl).details)
        .to eq([{ param: "metadata", code: "depth" }])
      expect(violations_for({ metadata: { "a" => [{ "b" => 1 }] } }, &decl).details)
        .to eq([{ param: "metadata", code: "depth" }])
    end

    it "bounds breadth with length: on the top-level key count" do
      decl = proc { permit_params(:create) { optional :metadata, :json, length: 0..2 } }
      expect(permit({ metadata: { "a" => 1, "b" => 2 } }, &decl)[:metadata].keys.length).to eq(2)
      expect(violations_for({ metadata: { "a" => 1, "b" => 2, "c" => 3 } }, &decl).details)
        .to eq([{ param: "metadata", code: "length" }])
    end

    it "runs validate: and transform: over the whole hash" do
      result = permit({ metadata: { "kind" => "a" } }) do
        permit_params(:create) do
          optional :metadata, :json,
                   validate: ->(h) { h.key?("kind") || :kind_required },
                   transform: ->(h) { h.merge("seen" => true) }
        end
      end
      expect(result[:metadata].to_h).to eq("kind" => "a", "seen" => true)

      violations = violations_for({ metadata: { "other" => 1 } }) do
        permit_params(:create) { optional :metadata, :json, validate: ->(h) { h.key?("kind") || :kind_required } }
      end
      expect(violations.details).to eq([{ param: "metadata", code: "kind_required" }])
    end

    it "does not transform a hash that failed its own bounds" do
      violations = violations_for({ metadata: { "a" => 1, "b" => 2 } }) do
        permit_params(:create) { optional :metadata, :json, length: 1, transform: ->(h) { h.merge("t" => 1) } }
      end
      expect(violations.details).to eq([{ param: "metadata", code: "length" }])
    end

    it "carries message:, desc:, sensitive: and nullable: like any other field" do
      result = permit({ metadata: nil }) do
        permit_params(:create) { optional :metadata, :json, nullable: true, sensitive: true }
      end
      expect(result.fetch("metadata")).to be_nil
      expect(Permittable.filter_parameter_registry.include?("metadata")).to be(true)

      violations = violations_for({ metadata: 1 }) do
        permit_params(:create) { optional :metadata, :json, message: "must be an object" }
      end
      expect(violations.details).to eq([{ param: "metadata", code: "invalid_type", message: "must be an object" }])
    end

    describe "macro validation" do
      it "rejects the string-only and array-only options" do
        %i[format normalize in of].each do |opt|
          expect { permittable_class { permit_params(:create) { optional :m, :json, opt => /x/ } } }
            .to raise_error(ArgumentError, /unknown option\(s\) :#{opt} for field :m/)
        end
      end

      it "rejects a nested block alongside the type" do
        expect { permittable_class { permit_params(:create) { optional(:m, :json) { required :a } } } }
          .to raise_error(ArgumentError, /takes a type OR a nested block/)
      end

      it "requires max_depth: to be a positive Integer" do
        expect { permittable_class { permit_params(:create) { optional :m, :json, max_depth: 0 } } }
          .to raise_error(ArgumentError, /:max_depth for :m must be a positive Integer/)
        expect { permittable_class { permit_params(:create) { optional :m, :json, max_depth: 1..3 } } }
          .to raise_error(ArgumentError, /:max_depth for :m must be a positive Integer/)
      end

      it "requires an authored default:/example: to be a Hash satisfying the field's own bounds" do
        expect { permittable_class { permit_params(:create) { optional :m, :json, default: [] } } }
          .to raise_error(ArgumentError, /:default for :m must be a Hash/)
        expect { permittable_class { permit_params(:create) { optional :m, :json, max_depth: 1, example: { "a" => { "b" => 1 } } } } }
          .to raise_error(ArgumentError, /:example for field :m violates its own contract \(depth\)/)
      end

      holds_non_finite = ->(at) { "holds NaN or Infinity at #{Regexp.escape(at)}, which JSON cannot carry" }

      # JSON has no NaN or Infinity: the exported default/example would make
      # JSON.generate raise when the document is written, long after the load.
      it "refuses an authored default:/example: holding a NaN or infinite Float, at any depth, at class load" do
        [Float::NAN, Float::INFINITY, -Float::INFINITY].each do |bad|
          { { "x" => bad } => "x", { "x" => [1, { "y" => bad }] } => "x[1].y" }.each do |value, at|
            %i[default example].each do |opt|
              expect { permittable_class { permit_params(:create) { optional :m, :json, opt => value } } }
                .to raise_error(ArgumentError, /:#{opt} for field :m violates its own contract \(#{holds_non_finite.call(at)}\)/)
            end
          end
        end
      end

      it "refuses a non-finite Float in a :json value inside an array's default:/example: too" do
        %i[default example].each do |opt|
          expect do
            permittable_class { permit_params(:create) { array(:items, opt => [{ "m" => { "x" => Float::NAN } }]) { optional :m, :json } } }
          end.to raise_error(ArgumentError,
                             /:#{opt} for array :items violates its own contract: items\[0\]\.m \(#{holds_non_finite.call('x')}\)/)
        end
      end

      # json_value exports a BigDecimal as its text, so a NaN or infinite one
      # printed as the String "NaN": not a JSON number, and not what a request
      # carrying one would hold.
      it "refuses an authored default:/example: holding a NaN or infinite BigDecimal, like a Float" do
        [BigDecimal("NaN"), BigDecimal("Infinity"), BigDecimal("-Infinity")].each do |bad|
          { { "x" => bad } => "x", { "x" => [1, { "y" => bad }] } => "x[1].y" }.each do |value, at|
            %i[default example].each do |opt|
              expect { permittable_class { permit_params(:create) { optional :m, :json, opt => value } } }
                .to raise_error(ArgumentError, /:#{opt} for field :m violates its own contract \(#{holds_non_finite.call(at)}\)/)
            end
          end
        end
      end

      it "still accepts a finite BigDecimal in an authored :json default:/example:" do
        expect { permittable_class { permit_params(:create) { optional :m, :json, default: { "x" => BigDecimal("1.5") } } } }
          .not_to raise_error
      end

      # The export prints a Time to nine digits, so a :json value finer than a
      # nanosecond was published as a different instant: refused like the same
      # Time on a :datetime field (and, as there, not a String that merely
      # spells one, which is just text in a :json value).
      it "refuses a Time finer than a nanosecond in an authored :json default:/example:, at any depth" do
        holds_time = ->(at) { "holds a Time at #{Regexp.escape(at)} finer than a nanosecond.*round\\(9\\)" }
        third = Time.utc(2026, 1, 1, 0, 0, Rational(1, 3))
        [third, Time.at(1.1).utc, DateTime.new(2026, 1, 1, 0, 0, Rational(1, 3)), third.in_time_zone("Tokyo")].each do |bad|
          { { "at" => bad } => "at", { "a" => [1, { "b" => bad }] } => "a[1].b" }.each do |value, at|
            %i[default example].each do |opt|
              expect { permittable_class { permit_params(:create) { optional :m, :json, opt => value } } }
                .to raise_error(ArgumentError, /:#{opt} for field :m violates its own contract \(#{holds_time.call(at)}/)
            end
          end
        end
      end

      it "still accepts a Time to the nanosecond, and a long fraction written as a String, in an authored :json value" do
        exact = Time.at(1, 100_000_000, :nsec).utc
        expect do
          permittable_class do
            permit_params(:create) do
              optional :m, :json, default: { "at" => exact, "now" => Time.now, "s" => "2026-01-01T00:00:00.1234567891Z" },
                                  example: { "at" => Time.utc(2026, 1, 1) }
            end
          end
        end.not_to raise_error
      end

      # A request sending "" for a nullable :json field is an explicit null, so
      # a blank default: reads as that nil, as a nullable scalar's does.
      it "reads a blank default:/example: on a nullable :json field as the nil a request gets" do
        klass = permittable_class { permit_params(:create) { optional :m, :json, nullable: true, default: "", example: "" } }
        expect(controller(klass).permitted_params).to eq("m" => nil)
        expect(controller(klass, params: { m: "" }).permitted_params).to eq("m" => nil)
        props = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]["m"]
        expect(props).to include("default" => nil)
        expect(props["examples"]).to eq([nil])
      end

      it "reads a blank default: on a nullable :json sub-field of an array of hashes as nil, as a request does" do
        klass = permittable_class do
          permit_params(:create) do
            array :rows, default: [{ "id" => 1 }] do
              required :id, :integer
              optional :meta, :json, nullable: true, default: ""
            end
          end
        end
        expect(controller(klass).permitted_params[:rows]).to eq([{ "id" => 1, "meta" => nil }])
        expect(controller(klass, params: { rows: [{ id: 1, meta: "" }] }).permitted_params[:rows]).to eq([{ "id" => 1, "meta" => nil }])
      end

      it "still refuses a blank default:/example: on a :json field that is not nullable, saying it must be a Hash" do
        %i[default example].each do |opt|
          expect { permittable_class { permit_params(:create) { optional :m, :json, opt => "" } } }
            .to raise_error(ArgumentError, /:#{opt} for :m must be a Hash/)
        end
      end

      it "still reads a request's hash as it always did, finite or not: only the authored value is held to JSON" do
        decl = proc { permit_params(:create) { optional :m, :json } }
        expect(permit({ m: { "x" => 1.5 } }, &decl)[:m]).to eq("x" => 1.5)
        expect(permit({ m: { "x" => Float::NAN } }, &decl)[:m]["x"]).to be_nan
      end

      it "reads an authored default:/example: as a request's hash is read: indifferent, and a copy" do
        theme = ->(prefs) { %w[light dark].include?(prefs[:theme]) }
        expect(permit({ prefs: { "theme" => "dark" } }) { permit_params(:create) { optional :prefs, :json, validate: theme } }[:prefs])
          .to eq("theme" => "dark")

        # The same hash, authored, passes the same validate:.
        klass = permittable_class do
          permit_params(:create) { optional :prefs, :json, validate: theme, default: { "theme" => "dark" }, example: { theme: "light" } }
        end
        expect(controller(klass).permitted_params[:prefs]).to eq("theme" => "dark")
        expect(Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]["prefs"])
          .to include("default" => { "theme" => "dark" }, "examples" => [{ "theme" => "light" }])

        # A validate: that edits its argument edits the copy a request would
        # hand it, never the host's own Hash, and that copy is what is stored.
        host = { "a" => 1, "b" => 2 }
        klass = permittable_class { permit_params(:create) { optional :m, :json, default: host, validate: ->(h) { h.delete("a") } } }
        expect(host).to eq("a" => 1, "b" => 2)
        expect(controller(klass).permitted_params[:m]).to eq("b" => 2)
        expect(controller(klass, params: { m: { "a" => 1, "b" => 2 } }).permitted_params[:m]).to eq("b" => 2)
      end

      it "publishes an example: as authored, however a mutating validate: edits the copy it is handed" do
        # An example documents what a client SENDS. A validate: that adds or
        # drops a key on its argument must not change what is published.
        adds = ->(prefs) { prefs["seen"] = true }
        drops = ->(prefs) { prefs.delete("theme") || true }
        klass = permittable_class do
          permit_params(:create) do
            optional :prefs, :json, example: { theme: "dark" }, validate: adds
            optional :meta,  :json, example: { "theme" => "dark" }, validate: drops
          end
        end
        properties = Permittable::JsonSchema.rule(klass.permit_rule_for("create"))["properties"]
        expect(properties["prefs"]["examples"]).to eq([{ "theme" => "dark" }])
        expect(properties["meta"]["examples"]).to eq([{ "theme" => "dark" }])

        # What is stored is still the request-shaped, frozen copy.
        example = klass.permittable_contracts.last[:fields].find { |f| f[:name] == :prefs }[:example]
        expect(example).to be_a(ActiveSupport::HashWithIndifferentAccess).and be_frozen
        expect(example[:theme]).to eq("dark")
      end
    end
  end

  # f.fields_for :addresses sends `user[addresses_attributes][0][city]`,
  # which Rack parses as a Hash keyed "0", "1", ... Strong params permits
  # that shape (its fields_for_style?) and accepts_nested_attributes_for
  # reads its values in order; an `array ... do` field answered 422.
  describe "an array of hashes sent the way fields_for sends one" do
    let(:decl) do
      proc do
        permit_params(:create, root: :user, unknown: :error) do
          required :name, :string
          array :addresses_attributes, length: 1..3 do
            optional :id, :integer
            required :city, :string
            optional :_destroy, :boolean
          end
        end
      end
    end

    let(:sent) do
      { "0" => { "city" => "Paris" }, "1" => { "id" => "7", "city" => "Rome", "_destroy" => "1" } }
    end

    it "reads an index-keyed Hash as the array of records it encodes, in the order sent" do
      expect(permit({ user: { name: "Jo", addresses_attributes: sent } }, &decl)[:addresses_attributes])
        .to eq([{ "city" => "Paris" }, { "id" => 7, "city" => "Rome", "_destroy" => true }])
      # A dynamically added record's index is often a timestamp.
      timestamped = { "1712345678901" => { "city" => "Oslo" } }
      expect(permit({ user: { name: "Jo", addresses_attributes: timestamped } }, &decl)[:addresses_attributes])
        .to eq([{ "city" => "Oslo" }])
    end

    it "checks those records as it checks an array's, length: included" do
      expect(violations_for({ user: { name: "Jo", addresses_attributes: { "0" => {} } } }, &decl).details)
        .to eq([{ param: "user.addresses_attributes[0].city", code: "missing" }])
      four = (0..3).to_h { |i| [i.to_s, { "city" => "C#{i}" }] }
      expect(violations_for({ user: { name: "Jo", addresses_attributes: four } }, &decl).details)
        .to eq([{ param: "user.addresses_attributes", code: "length" }])
    end

    it "still refuses any other Hash, as strong params would not read it as records either" do
      [{ "city" => "Paris" }, { "0" => "Paris" }, { "a" => { "city" => "Paris" } }].each do |value|
        expect(violations_for({ user: { name: "Jo", addresses_attributes: value } }, &decl).details)
          .to eq([{ param: "user.addresses_attributes", code: "invalid_type" }]), "for #{value.inspect}"
      end
    end

    it "reads an empty Hash as the empty array, which strong params also permits" do
      expect(permit({ user: { name: "Jo", addresses_attributes: {} } }) do
        permit_params(:create, root: :user) { array(:addresses_attributes) { required :city, :string } }
      end[:addresses_attributes]).to eq([])
      # length: sees it as [] too
      expect(violations_for({ user: { name: "Jo", addresses_attributes: {} } }, &decl).details)
        .to eq([{ param: "user.addresses_attributes", code: "length" }])
    end

    it "leaves a scalar array alone: an index-keyed Hash of scalars is not fields_for's shape" do
      ids = proc { permit_params(:create) { array :ids, of: :integer } }
      expect(violations_for({ ids: { "0" => "1" } }, &ids).details).to eq([{ param: "ids", code: "invalid_type" }])
    end
  end

  # collection_check_boxes and `select multiple: true` render a hidden
  # `name="post[tag_ids][]" value=""` so that unchecking every box still
  # sends the key. Strong params passes it through and ActiveRecord's ids
  # writer drops it; an `of: :integer` array cast it and failed, so every
  # submission of such a form was a 422, "nothing checked" included.
  describe "the blank element a form's hidden field sends" do
    let(:decl) { proc { permit_params(:create) { array :tag_ids, of: :integer, length: 0..2 } } }

    it "is dropped before casting, as \"\" is absent everywhere else" do
      expect(permit({ tag_ids: ["", "3"] }, &decl)[:tag_ids]).to eq([3])
      expect(permit({ tag_ids: [""] }, &decl)[:tag_ids]).to eq([])
      expect(permit({ tag_ids: ["", "3", "4"] }, &decl)[:tag_ids]).to eq([3, 4])
    end

    it "keeps the client's own indices in violation paths, and counts length: after dropping" do
      expect(violations_for({ tag_ids: ["", "3", "x"] }, &decl).details).to eq([{ param: "tag_ids[2]", code: "invalid_type" }])
      expect(violations_for({ tag_ids: ["", "1", "2", "3"] }, &decl).details).to eq([{ param: "tag_ids", code: "length" }])
    end

    it "drops it from a :string array too, rather than keeping a blank tag" do
      tags = proc { permit_params(:create) { array :tags, of: :string } }
      expect(permit({ tags: ["", "ruby"] }, &tags)[:tags]).to eq(["ruby"])
    end

    it "still refuses a null element, which no form sends" do
      expect(violations_for({ tag_ids: [nil] }, &decl).details).to eq([{ param: "tag_ids[0]", code: "invalid_type" }])
    end
  end

  describe ":file (uploads)" do
    let(:upload) { Rack::Test::UploadedFile.new(StringIO.new("hello"), "text/plain", original_filename: "a.txt") }
    let(:decl) { proc { permit_params(:create) { optional :avatar, :file } } }

    it "passes a Rack::Test::UploadedFile through uncast" do
      expect(permit({ avatar: upload }, &decl)[:avatar]).to equal(upload)
    end

    it "passes an ActionDispatch::Http::UploadedFile through uncast" do
      http = ActionDispatch::Http::UploadedFile.new(tempfile: Tempfile.new("up"), filename: "a.txt", type: "text/plain")
      expect(permit({ avatar: http }, &decl)[:avatar]).to equal(http)
    end

    it "refuses anything else as invalid_type, a String included" do
      ["hello", 1, true, { a: 1 }, ["x"]].each do |value|
        expect(violations_for({ avatar: value }, &decl).details).to eq([{ param: "avatar", code: "invalid_type" }])
      end
    end

    it "reads nil and \"\" as absent, which is what an empty file input sends" do
      expect(permit({ avatar: "" }, &decl)).not_to have_key(:avatar)
      must = proc { permit_params(:create) { required :avatar, :file } }
      expect(violations_for({ avatar: "" }, &must).details).to eq([{ param: "avatar", code: "missing" }])
    end

    it "takes required, nullable, validate:, transform:, desc: and sensitive:" do
      blk = proc do
        permit_params(:create) do
          optional :a, :file, nullable: true, desc: "Avatar", sensitive: true,
                              validate: ->(f) { f.size <= 3 }, transform: ->(f) { f.original_filename }
        end
      end
      expect(violations_for({ a: upload }, &blk).details).to eq([{ param: "a", code: "invalid" }])
      small = Rack::Test::UploadedFile.new(StringIO.new("hi"), "text/plain", original_filename: "s.txt")
      expect(permit({ a: small }, &blk)[:a]).to eq("s.txt")
      expect(permit({ a: "" }, &blk)[:a]).to be_nil
    end

    it "refuses in:, length:, format:, normalize:, default: and example: at class load" do
      { in: %w[a], length: 1..2, format: :email, normalize: :strip, default: "x", example: "x" }.each do |opt, value|
        expect { permittable_class { permit_params(:create) { optional :f, :file, opt => value } } }
          .to raise_error(ArgumentError, /:#{opt} is not supported on :file fields \(field :f is :file\)/)
      end
    end

    it "works as the element type of an array, dropping a blank element as #111 does" do
      files = proc { permit_params(:create) { array :docs, of: :file, length: 0..2 } }
      expect(permit({ docs: ["", upload] }, &files)[:docs]).to eq([upload])
      expect(violations_for({ docs: [upload, "x"] }, &files).details).to eq([{ param: "docs[1]", code: "invalid_type" }])
      expect { permittable_class { permit_params(:create) { array :docs, of: :file, default: [] } } }
        .to raise_error(ArgumentError, /:default is not supported on :file fields/)
    end

    describe "through a real multipart request", :integration do
      let(:controller) do
        IntegrationHarness.build_controller do
          include Permittable

          permit_params :create, root: :doc, unknown: :error do
            required :title, :string
            optional :file, :file, validate: ->(f) { f.original_filename.end_with?(".txt") }
            array :files, of: :file
          end

          def create
            render json: { names: [permitted_params[:file], *permitted_params[:files]].compact.map(&:original_filename) }
          end
        end
      end

      it "accepts the uploads a multipart body carries" do
        result = IntegrationHarness.dispatch(
          controller, :create, method: "POST",
                               multipart: [["doc[title]", "t"], ["doc[file]", "hi", "a.txt"],
                                           ["doc[files][]", "hi", "b.txt"], ["doc[files][]", "", nil]]
        )
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["names"]).to eq(%w[a.txt b.txt])
      end

      it "still runs validate: on the upload" do
        result = IntegrationHarness.dispatch(controller, :create, method: "POST",
                                                                  multipart: [["doc[title]", "t"], ["doc[file]", "hi", "a.bin"]])
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "doc.file", "code" => "invalid" }])
        # a plain field where an upload belongs is refused by type
        result = IntegrationHarness.dispatch(controller, :create, method: "POST",
                                                                  multipart: [["doc[title]", "t"], ["doc[file]", "plain text"]])
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "doc.file", "code" => "invalid_type" }])
      end
    end
  end

  describe "array length: as a bound, not just a report" do
    it "stops at the length violation instead of checking every element" do
      decl = proc { permit_params(:create) { array :tags, of: :string, length: 0..2 } }
      # Every element is also wrong-typed; none of that is reported, because
      # the array is already rejected on its count.
      e = violations_for({ tags: Array.new(500) { |i| { "not" => i } } }, &decl)
      expect(e.details).to eq([{ param: "tags", code: "length" }])
    end

    it "does the same for an array of nested hashes, where each element would violate loudly" do
      decl = proc do
        permit_params(:create) do
          array :line_items, length: 1..2 do
            required :sku, :string
            required :qty, :integer
          end
        end
      end
      e = violations_for({ line_items: Array.new(300) { {} } }, &decl)
      expect(e.details).to eq([{ param: "line_items", code: "length" }])
    end

    it "does not hand validate: or transform: an array the contract already rejected" do
      seen = []
      decl = proc do
        permit_params(:create) do
          array :tags, of: :string, length: 0..1,
                       validate: ->(a) { seen << [:validate, a.length] }, transform: ->(_a) { seen << :transform }
        end
      end
      violations_for({ tags: %w[a b c] }, &decl)
      expect(seen).to be_empty
    end

    it "still reports element violations for an array within its bounds" do
      decl = proc { permit_params(:create) { array :tags, of: :integer, length: 0..5 } }
      e = violations_for({ tags: %w[1 x y] }, &decl)
      expect(e.details).to eq([{ param: "tags[1]", code: "invalid_type" }, { param: "tags[2]", code: "invalid_type" }])
    end

    it "leaves an array with no declared length: exactly as it was" do
      decl = proc { permit_params(:create) { array :tags, of: :integer } }
      e = violations_for({ tags: %w[1 x] }, &decl)
      expect(e.details).to eq([{ param: "tags[1]", code: "invalid_type" }])
    end

    it "keeps a valid array valid" do
      result = permit({ tags: %w[1 2] }) { permit_params(:create) { array :tags, of: :integer, length: 0..5 } }
      expect(result[:tags]).to eq([1, 2])
    end

    it "refuses an authored default: that is itself outside the bound, at class load" do
      expect { permittable_class { permit_params(:create) { array :t, of: :string, length: 0..1, default: %w[a b] } } }
        .to raise_error(ArgumentError, /:default for array :t violates its own contract: t \(length\)/)
      expect { permittable_class { permit_params(:create) { array :t, of: :string, length: 0..2, example: %w[a b] } } }
        .not_to raise_error
    end
  end

  describe "rule matching and inheritance" do
    it "the LAST matching rule wins and no positional actions means catch-all" do
      klass = permittable_class do
        permit_params { required :anything, :string }
        permit_params(:create) { required :name, :string }
      end
      expect(controller(klass, params: { name: "a" }, action: "create").permitted_params[:name]).to eq("a")
      expect(controller(klass, params: { anything: "x" }, action: "destroy").permitted_params[:anything]).to eq("x")
    end

    it "subclasses inherit contracts copy-on-write and can override" do
      parent = permittable_class { permit_params(:create) { required :name, :string } }
      child = Class.new(parent) { permit_params(:create) { required :title, :string } }

      expect(controller(child, params: { title: "t" }).permitted_params[:title]).to eq("t")
      expect(controller(parent, params: { name: "n" }).permitted_params[:name]).to eq("n")
      expect(parent.permittable_contracts.length).to eq(1)
    end

    it "exposes the contract registry for introspection" do
      klass = permittable_class { permit_params(:create, root: :user) { required :name, :string, length: 1..80 } }
      rule = klass.permit_rule_for(:create)
      expect(rule[:root]).to eq(:user)
      expect(rule[:fields].first).to include(name: :name, kind: :scalar, type: :string, required: true, length: 1..80)
      expect(klass.permit_rule_for(:destroy)).to be_nil
    end

    it "raises ArgumentError (programmer error) when no contract covers the action" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      expect { controller(klass, params: {}, action: "destroy").permitted_params }
        .to raise_error(ArgumentError, /no params contract declared covering #destroy/)
    end
  end

  describe "memoization and enforcement" do
    it "memoizes per action" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(klass, params: { name: "a" })
      expect(c.permitted_params).to equal(c.permitted_params)
    end

    it "enforce_params_contract validates only rules that opted in" do
      lazy = permittable_class { permit_params(:create) { required :name, :string } }
      expect { controller(lazy, params: {}).enforce_params_contract }.not_to raise_error

      eager = permittable_class { permit_params(:create, enforce: true) { required :name, :string } }
      expect { controller(eager, params: {}).enforce_params_contract }
        .to raise_error(described_class::InvalidParameters)
    end
  end

  describe "observability" do
    it "registers sensitive: fields (nested included) with the FilterParameterRegistry" do
      permittable_class do
        permit_params(:create) do
          required :name, :string
          optional :ssn,  :string, sensitive: true
          optional :bank do
            required :iban, :string, sensitive: true
          end
        end
      end
      expect(Permittable.filter_parameter_registry.include?("ssn")).to be(true)
      expect(Permittable.filter_parameter_registry.include?("iban")).to be(true)
      expect(Permittable.filter_parameter_registry.include?("name")).to be(false)
    end

    it "registers a sensitive: :file field, so its filename is filtered from the logs" do
      permittable_class { permit_params(:create) { optional :passport_scan, :file, sensitive: true } }
      expect(Permittable.filter_parameter_registry.include?("passport_scan")).to be(true)
    end

    it "cascades sensitive: from a nested block to every field inside it" do
      permittable_class do
        permit_params(:create) do
          optional :payment, sensitive: true do
            required :card_number, :string
            optional :cvv, :string
            optional :billing do
              optional :postcode, :string
            end
          end
        end
      end
      registry = Permittable.filter_parameter_registry
      %w[payment card_number cvv billing postcode].each do |name|
        expect(registry.include?(name)).to be(true), "expected :#{name} to be registered"
      end
    end

    it "cascades sensitive: from an array block to its element fields" do
      permittable_class do
        permit_params(:create) do
          array :cards, sensitive: true do
            required :pan, :string
            optional :expiry, :string
          end
        end
      end
      expect(Permittable.filter_parameter_registry.include?("pan")).to be(true)
      expect(Permittable.filter_parameter_registry.include?("expiry")).to be(true)
    end

    it "lets a sub-field opt OUT with sensitive: false, for a name too generic to redact app-wide" do
      permittable_class do
        permit_params(:create) do
          optional :payment, sensitive: true do
            required :card_number, :string
            # "id" would match user_id, valid, identity... app-wide.
            optional :id, :string, sensitive: false
            optional :meta, sensitive: false do
              optional :name, :string
            end
          end
        end
      end
      registry = Permittable.filter_parameter_registry
      expect(registry.include?("card_number")).to be(true)
      expect(registry.include?("id")).to be(false)
      expect(registry.include?("meta")).to be(false)
      expect(registry.include?("name")).to be(false)
    end

    it "does not register anything inside a container that is not sensitive" do
      permittable_class do
        permit_params(:create) do
          optional :bank do
            required :iban, :string, sensitive: true
            optional :branch, :string
          end
        end
      end
      registry = Permittable.filter_parameter_registry
      expect(registry.include?("iban")).to be(true)
      expect(registry.include?("bank")).to be(false)
      expect(registry.include?("branch")).to be(false)
    end

    it "actually redacts the nested values a Rails log would print" do
      permittable_class do
        permit_params(:create) do
          optional :ssn, :string, sensitive: true
          optional :payment, sensitive: true do
            required :card_number, :string
            optional :cvv, :string
            optional :billing do
              optional :postcode, :string
            end
          end
          array :cards, sensitive: true do
            required :pan, :string
          end
        end
      end
      filter = ActiveSupport::ParameterFilter.new([Permittable.filter_parameter_registry.to_proc])
      expect(filter.filter("ssn" => "111-22-3333",
                           "payment" => { "card_number" => "4111111111111111", "cvv" => "123",
                                          "billing" => { "postcode" => "SW1A 1AA" } },
                           "cards" => [{ "pan" => "5555555555554444" }]))
        .to eq("ssn" => "[FILTERED]",
               "payment" => { "card_number" => "[FILTERED]", "cvv" => "[FILTERED]",
                              "billing" => { "postcode" => "[FILTERED]" } },
               "cards" => [{ "pan" => "[FILTERED]" }])
    end

    it "stamps the cascade onto the field, so every reader of the contract agrees" do
      klass = permittable_class do
        permit_params(:create) do
          optional :payment, sensitive: true do
            required :card_number, :string
            optional :id, :string, sensitive: false
          end
        end
      end
      payment = klass.permit_rule_for(:create)[:fields].first
      card_number, id = payment[:fields]
      expect(card_number[:sensitive]).to be(true)
      expect(id[:sensitive]).to be(false)
    end

    describe "sensitive: name publication" do
      # A proc filter can only redact Strings, and ParameterFilter never calls
      # one for a Hash value at all — so the name has to reach Rails as a NAME
      # too. Permittable::Railtie installs the sink that does it; this covers
      # the publication itself, with no Rails in sight.
      after { Permittable.sensitive_parameter_sinks.clear }

      it "publishes every sensitive: name to an installed sink, nested ones included" do
        seen = []
        Permittable.on_sensitive_parameter { |name| seen << name }
        permittable_class do
          permit_params(:create) do
            required :name, :string
            optional :pin_code, :integer, sensitive: true
            optional :payment, sensitive: true do
              required :card_number, :string, sensitive: true
            end
          end
        end
        expect(seen).to contain_exactly("pin_code", "payment", "card_number")
      end

      it "replays the names already registered, so a late sink misses nothing" do
        # A contract can be declared before the Railtie's initializer runs —
        # a Permittable::Contract at require time, an eager-loaded controller.
        permittable_class { permit_params(:create) { optional :ssn, :string, sensitive: true } }
        seen = []
        Permittable.on_sensitive_parameter { |name| seen << name }

        expect(seen).to eq(["ssn"])
      end

      it "publishes the name normalized, however the field declared it" do
        seen = []
        Permittable.on_sensitive_parameter { |name| seen << name }
        permittable_class { permit_params(:create) { optional :SSN, :string, sensitive: true } }

        expect(seen).to eq(["ssn"])
      end

      it "reads sensitive_parameter_sinks under the same mutex on_sensitive_parameter appends under" do
        # on_sensitive_parameter's `<<` is guarded by @registry_mutex. On MRI
        # the GVL papers over an unguarded reader racing that append, but on
        # JRuby/TruffleRuby (real Rails deployment targets) a class-loading
        # `sensitive: true` contract reading the Array concurrently with a
        # sink being installed is an unsynchronized concurrent mutation during
        # iteration. Rather than try to force that timing-dependent failure,
        # assert the invariant that rules it out: every read of
        # sensitive_parameter_sinks happens while @registry_mutex is held,
        # exactly like the append does.
        mutex = Permittable.instance_variable_get(:@registry_mutex)
        Permittable.filter_parameter_registry # pre-warm: its own lazy-init locking would otherwise confound the reads we're recording below
        lock_states = []
        allow(Permittable).to receive(:sensitive_parameter_sinks).and_wrap_original do |original, *args|
          lock_states << mutex.locked?
          original.call(*args)
        end

        permittable_class { permit_params(:create) { optional :sink_race_probe, :string, sensitive: true } }

        expect(lock_states).not_to be_empty
        expect(lock_states).to all(be(true))
      end
    end

    describe "the filter proc the Railtie appends" do
      # Rails runs railtie initializers BEFORE config/initializers, so an app
      # or host gem that swaps the registry does so AFTER the Railtie has
      # already appended its proc.
      after { Permittable.filter_parameter_registry = nil }

      def boot_filter
        ActiveSupport::ParameterFilter.new([Permittable.filter_parameter_proc])
      end

      it "redacts through whichever registry is current, not the one present at boot" do
        filter = boot_filter # boot: proc appended
        pooled = Permittable::FilterParameterRegistry.new
        Permittable.filter_parameter_registry = pooled # initializer: swap
        permittable_class { permit_params(:create) { optional :ssn, :string, sensitive: true } }

        expect(pooled.include?("ssn")).to be(true)
        expect(filter.filter("ssn" => "111-22-3333")).to eq("ssn" => "[FILTERED]")
      end

      it "is a stable object, so the Railtie's idempotence check still holds" do
        expect(Permittable.filter_parameter_proc).to be(Permittable.filter_parameter_proc)
        Permittable.filter_parameter_registry = Permittable::FilterParameterRegistry.new
        expect(Permittable.filter_parameter_proc).to be(Permittable.filter_parameter_proc)
      end

      it "still redacts through the default registry when nothing is swapped" do
        filter = boot_filter
        permittable_class { permit_params(:create) { optional :ssn, :string, sensitive: true } }
        expect(filter.filter("ssn" => "111-22-3333")).to eq("ssn" => "[FILTERED]")
      end

      it "carries entries registered BEFORE the swap into the new registry" do
        filter = boot_filter
        # A contract that loaded before the initializer ran — eager loading,
        # or any file required ahead of the swap.
        permittable_class { permit_params(:create) { optional :ssn, :string, sensitive: true } }

        pooled = Permittable::FilterParameterRegistry.new
        Permittable.filter_parameter_registry = pooled

        permittable_class { permit_params(:create) { optional :pin, :string, sensitive: true } }

        expect(pooled.include?("ssn")).to be(true)
        # Without the carry-forward this is the mirror image of the bug above:
        # the swap redacts only what was registered after it.
        expect(filter.filter("ssn" => "111-22-3333", "pin" => "1234", "note" => "keep"))
          .to eq("ssn" => "[FILTERED]", "pin" => "[FILTERED]", "note" => "keep")
      end

      it "refuses a registry that cannot be turned into a filter, at the swap rather than per request" do
        expect { Permittable.filter_parameter_registry = Set.new }
          .to raise_error(ArgumentError, /must respond to #to_proc \(got Set\)/)
        expect(Permittable.filter_parameter_registry).to be_a(Permittable::FilterParameterRegistry)
      end

      it "accepts a registry whose proc takes Rails' three-argument filter shape" do
        three = Class.new do
          def add(name) = names << name.to_s
          def names = (@names ||= [])
          def include?(key) = names.any? { |n| key.to_s.include?(n) }

          def to_proc
            registry = self
            ->(key, value, _original) { value.replace("[FILTERED]") if value.is_a?(String) && registry.include?(key) }
          end
        end.new
        Permittable.filter_parameter_registry = three
        permittable_class { permit_params(:create) { optional :ssn, :string, sensitive: true } }
        expect(boot_filter.filter("ssn" => "111-22-3333")).to eq("ssn" => "[FILTERED]")
      end
    end

    it "instruments invalid_parameters.permittable with the violation details" do
      events = []
      subscription = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
        events << payload
      end
      begin
        violations_for({}) { permit_params(:create) { required :name, :string } }
      ensure
        ActiveSupport::Notifications.unsubscribe(subscription)
      end
      expect(events.length).to eq(1)
      expect(events.first[:action]).to eq("create")
      expect(events.first[:details]).to eq([{ param: "name", code: "missing" }])
      expect(events.first[:mode]).to eq(:enforce)
    end

    it "instruments a rejected request exactly ONCE, however often the params are read" do
      klass = permittable_class { permit_params(:create, root: :user) { required :name, :string } }
      c = controller(klass, params: { user: {} })
      events = recording_notifications do
        c.permittable_violations
        3.times do
          c.permitted_params
        rescue described_class::InvalidParameters
          nil
        end
      end
      expect(events.length).to eq(1)
      expect(events.first[:details]).to eq([{ param: "user.name", code: "missing" }])
    end

    it "memoizes the rejection itself, re-raising the same error rather than revalidating" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(klass, params: {})
      errors = Array.new(2) do
        c.permitted_params
      rescue described_class::InvalidParameters => e
        e
      end
      expect(errors.last).to be(errors.first)
      expect(c.permittable_violations).to eq([{ param: "name", code: "missing" }])
    end

    it "never memoizes ArgumentError — a missing contract is a programmer error, not a rejection" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(klass, params: { name: "x" }, action: "archive")
      2.times do
        expect { c.permitted_params }.to raise_error(ArgumentError, /no params contract declared/)
      end
    end

    it "keys the rejection memo per action, so a second action validates and instruments on its own" do
      klass = permittable_class do
        permit_params(:create) { required :name, :string }
        permit_params(:update) { required :email, :string }
      end
      c = controller(klass, params: {})
      events = recording_notifications do
        2.times do
          c.permitted_params(:create)
        rescue described_class::InvalidParameters
          nil
        end
        2.times do
          c.permitted_params(:update)
        rescue described_class::InvalidParameters
          nil
        end
      end
      expect(events.map { |e| e[:details] })
        .to eq([[{ param: "name", code: "missing" }], [{ param: "email", code: "missing" }]])
    end

    it "does not adopt an unrelated exception as the memoized rejection's cause" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(klass, params: {})
      first = begin
        c.permitted_params
      rescue described_class::InvalidParameters => e
        e
      end
      # A re-read from inside a rescue of something else: Ruby would otherwise
      # attach that exception to the memoized error as its cause, permanently.
      again = begin
        begin
          raise IOError, "unrelated"
        rescue IOError
          c.permitted_params
        end
      rescue described_class::InvalidParameters => e
        e
      end
      expect(again).to be(first)
      expect(again.cause).to be_nil
    end

    it "keeps a clean read memoized and silent" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(klass, params: { name: "x" })
      events = recording_notifications { expect(c.permitted_params).to be(c.permitted_params) }
      expect(events).to be_empty
    end

    it "renders the shared error envelope from render_invalid_parameters" do
      klass = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(klass, params: {})
      begin
        c.permitted_params
      rescue described_class::InvalidParameters => e
        c.render_invalid_parameters(e)
      end
      expect(c.rendered[:status]).to eq(422)
      expect(c.rendered[:json][:error][:code]).to eq("invalid_parameters")
      expect(c.rendered[:json][:error][:details]).to eq([{ param: "name", code: "missing" }])
    end

    # Rack >= 3.1 deprecates the symbol :unprocessable_entity (it is
    # :unprocessable_content there) and Rails 7.1 hands it to Rack as is, so
    # the gem gives `render` the number, which means the same on every Rack.
    describe "the status it hands to render" do
      def rendered_for(params, format: :envelope)
        Permittable.error_format = format
        c = controller(permittable_class { permit_params(:create, root: :user) { required :name, :string } },
                       params: params)
        begin
          c.permitted_params
        rescue described_class::InvalidParameters => e
          c.render_invalid_parameters(e)
        end
        c.rendered
      end

      after { Permittable.error_format = :envelope }

      it "is the Integer 422 for a field violation and 400 for a missing root, in either format" do
        %i[envelope problem].each do |format|
          expect(rendered_for({ user: {} }, format: format)[:status]).to eq(422)
          expect(rendered_for({}, format: format)[:status]).to eq(400)
        end
      end

      it "is an Integer on a bare Metal controller, which has no render" do
        metal = Class.new do
          include Permittable

          attr_accessor :params, :status, :content_type, :response_body

          permit_params(:create, root: :user) { required :name, :string }
          def action_name = "create"
        end.new
        metal.params = ActiveSupport::HashWithIndifferentAccess.new(user: {})
        begin
          metal.permitted_params
        rescue described_class::InvalidParameters => e
          metal.render_invalid_parameters(e)
        end
        expect(metal.status).to eq(422)
      end

      it "leaves InvalidParameters#status, and what a host's render_error receives, as the symbol" do
        klass = permittable_class do
          permit_params(:create) { required :name, :string }
          def render_error(message:, status:, code:)
            render(json: { message: message, code: code }, status: status)
          end
        end
        c = controller(klass, params: {})
        error = begin
          c.permitted_params
        rescue described_class::InvalidParameters => e
          e
        end
        c.render_invalid_parameters(error)
        expect([error.status, c.rendered[:status]]).to eq(%i[unprocessable_entity unprocessable_entity])
      end

      it "renders a status that is neither Symbol, String nor Integer as it was handed over, without raising" do
        controller_class = Class.new(ActionController::API) do
          include Permittable
        end
        [nil, 422.0].each do |odd|
          controller_class.send(:define_method, :create) { raise Permittable::InvalidParameters.new("x", status: odd) }
          result = IntegrationHarness.dispatch(controller_class, :create, method: "POST")
          expect([odd, result.status]).to eq([odd, odd.nil? ? 200 : 422])
        end
      end

      it "gives a real controller's 422 response no Rack deprecation warning" do
        controller_class = Class.new(ActionController::API) do
          include Permittable

          permit_params(:create, root: :user) { required :name, :string }
          def create = render(json: permitted_params)
        end
        warnings = []
        allow(Warning).to receive(:warn) { |message, **| warnings << message }
        result = IntegrationHarness.dispatch(controller_class, :create, method: "POST", json: { user: { zip: 1 } })
        expect([result.status, warnings.grep(/deprecated/)]).to eq([422, []])
      end
    end
  end

  # Rails merges the route's controller, action and format into params, over
  # the body's. A rootless contract declaring one would read the route's value
  # while the exports documented a body property, so permit_params refuses it.
  describe "router keys as field names", :integration do
    let(:routed) { { "controller" => "x", "action" => "create", "format" => "json" } }

    %w[action controller].each do |key|
      it "refuses a rootless :#{key} field at class load, naming the fix" do
        expect do
          IntegrationHarness.build_controller do
            include Permittable

            permit_params(:create, enforce: true) { optional key.to_sym, :string }
          end
        end.to raise_error(ArgumentError, /rootless contract cannot declare :#{key}.*Wrap the fields in root:.*rename the param/)
      end
    end

    it "refuses one pulled in by a field group, and names every clash" do
      group = Permittable.fields { optional :controller, :string }
      expect do
        IntegrationHarness.build_controller do
          include Permittable

          permit_params(:create) do
            use group
            optional :action, :string
          end
        end
      end.to raise_error(ArgumentError, /cannot declare :controller, :action|cannot declare :action, :controller/)
    end

    # The route's format (the URL extension, or a route's format: default)
    # fills it; the OpenAPI export documents that, so it is not refused.
    it "accepts a rootless :format field, which reads the route's format and not the body's" do
      formatted = IntegrationHarness.build_controller do
        include Permittable

        permit_params(:create, enforce: true) { optional :format, :string }
        def create = render(json: permitted_params)
      end
      reply = IntegrationHarness.dispatch(formatted, :create, method: "POST", path_params: routed, json: { format: "client-fmt" })
      expect([reply.status, JSON.parse(reply.body)]).to eq([200, { "format" => "json" }])
    end

    it "accepts the client's value under a root" do
      rooted = IntegrationHarness.build_controller do
        include Permittable

        permit_params(:create, root: :job, enforce: true) do
          optional :action, :string
          optional :format, :string
        end
        def create = render(json: permitted_params)
      end
      reply = IntegrationHarness.dispatch(rooted, :create, method: "POST", path_params: routed,
                                                           json: { job: { action: "client-action", format: "client-fmt" } })
      expect([reply.status, JSON.parse(reply.body)]).to eq([200, { "action" => "client-action", "format" => "client-fmt" }])
    end

    it "accepts the client's value in a nested field" do
      nested = IntegrationHarness.build_controller do
        include Permittable

        permit_params(:create, enforce: true) { optional(:step) { optional :action, :string } }
        def create = render(json: permitted_params)
      end
      reply = IntegrationHarness.dispatch(nested, :create, method: "POST", path_params: routed,
                                                           json: { step: { action: "client-action" } })
      expect([reply.status, JSON.parse(reply.body)]).to eq([200, { "step" => { "action" => "client-action" } }])
    end

    it "leaves a standalone Contract, which has no router, free to declare one" do
      contract = Permittable::Contract.new { optional :action, :string }
      expect(contract.call("action" => "client-action").params).to eq("action" => "client-action")
    end
  end

  describe "delegating to the host's render_error" do
    def rejected(klass)
      c = controller(klass, params: {})
      begin
        c.permitted_params
      rescue described_class::InvalidParameters => e
        c.render_invalid_parameters(e)
      end
      c
    end

    def host_with(&render_error)
      permittable_class do
        permit_params(:create) { required :name, :string }
        class_eval(&render_error)
      end
    end

    it "passes errors: to a render_error that takes it" do
      klass = host_with do
        def render_error(message:, status:, code: nil, errors: nil)
          render(json: { host: true, message: message, code: code, errors: errors }, status: status)
        end
      end
      expect(rejected(klass).rendered[:json]).to include(host: true, code: "invalid_parameters",
                                                         errors: [{ param: "name", code: "missing" }])
    end

    it "keeps a three-keyword render_error working, as documented, instead of raising" do
      klass = host_with do
        def render_error(message:, status:, code:)
          render(json: { host: true, message: message, code: code }, status: status)
        end
      end
      c = rejected(klass)
      expect(c.rendered[:status]).to eq(:unprocessable_entity)
      expect(c.rendered[:json]).to include(host: true, code: "invalid_parameters")
    end

    it "passes errors: to a render_error that takes any keyword" do
      klass = host_with do
        def render_error(**kwargs)
          render(json: kwargs.merge(host: true), status: kwargs[:status])
        end
      end
      expect(rejected(klass).rendered[:json]).to include(host: true, errors: [{ param: "name", code: "missing" }])
    end

    it "delegates to a private render_error, the usual spelling for a helper that must not be an action" do
      klass = host_with do
        private

        def render_error(message:, status:, code: nil, errors: nil)
          render(json: { host: true, message: message, code: code, errors: errors }, status: status)
        end
      end
      expect(rejected(klass).rendered[:json]).to include(host: true, errors: [{ param: "name", code: "missing" }])
    end

    # The gem always passes message:, code: and status:, so a private
    # helper is used only when it takes all three and requires nothing else.
    # Anything narrower was never consulted, and calling it would raise: a
    # 500 on every rejection, the bug this delegation exists to avoid.
    it "leaves a private render_error with some other signature alone, as before" do
      inline = { success: false, error: { message: "Invalid parameters: name (missing)", code: "invalid_parameters",
                                          details: [{ param: "name", code: "missing" }] } }
      signatures = [
        "message, status",
        "message:, status:",
        "message:, status: :bad_request",
        "message:, status:, code:, details:",
        "msg = nil, status: 500, message: nil"
      ]
      signatures.each do |signature|
        klass = host_with do
          class_eval <<~RUBY, __FILE__, __LINE__ + 1
            # private def render_error(message:, status:) = render(json: { unrelated: true }, status: 500)
            private def render_error(#{signature}) = render(json: { unrelated: true }, status: 500)
          RUBY
        end
        expect(rejected(klass).rendered[:json]).to eq(inline), "for render_error(#{signature})"
      end
    end

    it "passes errors: in the trailing Hash of a render_error(*args) host" do
      klass = host_with do
        def render_error(*args)
          options = args.last
          render(json: options.merge(host: true), status: options[:status])
        end
      end
      expect(rejected(klass).rendered[:json]).to include(host: true, code: "invalid_parameters",
                                                         errors: [{ param: "name", code: "missing" }])
    end

    it "still delegates, with errors:, to a render_error served by method_missing without respond_to_missing?" do
      klass = host_with do
        # define_method on purpose: this host is exactly the unusual shape
        # (no respond_to_missing?) the lint cops would steer people away from.
        define_method(:respond_to?) { |name, *rest| name == :render_error || super(name, *rest) }

        define_method(:method_missing) do |name, *args, **kwargs, &block|
          next super(name, *args, **kwargs, &block) unless name == :render_error

          render(json: kwargs.merge(host: true), status: kwargs[:status])
        end
      end
      expect(rejected(klass).rendered[:json]).to include(host: true, code: "invalid_parameters",
                                                         errors: [{ param: "name", code: "missing" }])
    end

    it "renders the inline shape, not a 500, when only respond_to?(…, true) claims a render_error that has no Method" do
      klass = host_with do
        define_method(:respond_to?) { |name, include_all = false| (include_all && name == :render_error) || super(name, include_all) }
      end
      expect(rejected(klass).rendered[:json]).to include(success: false)
    end
  end

  describe "bounded prose: log lines and summaries" do
    def logging_controller(klass, params:, action: "create")
      c = controller(klass, params: params, action: action)
      lines = []
      logger = Object.new
      logger.define_singleton_method(:warn) { |message| lines << message }
      c.define_singleton_method(:logger) { logger }
      [c, lines]
    end

    let(:many) { Array.new(5_000) { |i| ["extra_#{i}", "v"] }.to_h.merge("a" => "x") }

    it "lists at most ten unknown keys and counts the rest, instead of writing them all" do
      klass = permittable_class { permit_params(:create, unknown: :log) { required :a, :string } }
      c, lines = logging_controller(klass, params: many)
      c.permitted_params
      expect(lines.length).to eq(1)
      expect(lines.first.bytesize).to be < 400
      expect(lines.first).to include("extra_0, extra_1")
      expect(lines.first).to match(/and 4990 more/)
    end

    it "lists them in full when there are ten or fewer" do
      klass = permittable_class { permit_params(:create, unknown: :log) { required :a, :string } }
      c, lines = logging_controller(klass, params: { "a" => "x", "b" => 1, "c" => 2 })
      c.permitted_params
      expect(lines.first).to end_with("contract: b, c")
      expect(lines.first).not_to include("more")
    end

    it "bounds the exception summary while details stays complete" do
      klass = permittable_class { permit_params(:create, unknown: :error) { required :a, :string } }
      e = begin
        controller(klass, params: many).permitted_params
      rescue described_class::InvalidParameters => e
        e
      end
      expect(e.message.bytesize).to be < 400
      expect(e.message).to match(/and 4990 more/)
      # The machine-readable channel is untouched: every offender is still named.
      expect(e.details.length).to eq(5_000)
      expect(e.details.first).to eq(param: "extra_0", code: "unknown")
    end

    it "bounds the monitor-mode warn line too, and still instruments every violation" do
      klass = permittable_class { permit_params(:create, unknown: :error, mode: :monitor) { required :a, :string } }
      c, lines = logging_controller(klass, params: many)
      events = []
      subscription = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
        events << payload
      end
      begin
        c.permitted_params
      ensure
        ActiveSupport::Notifications.unsubscribe(subscription)
      end
      expect(lines.first.bytesize).to be < 400
      expect(lines.first).to match(/and 4990 more/)
      expect(events.first[:details].length).to eq(5_000)
    end

    it "lists exactly ten without a count, and eleven with one" do
      klass = permittable_class { permit_params(:create, unknown: :log) { required :a, :string } }
      ten = Array.new(10) { |i| ["k#{i}", "v"] }.to_h.merge("a" => "x")
      c, lines = logging_controller(klass, params: ten)
      c.permitted_params
      expect(lines.first).to end_with("contract: k0, k1, k2, k3, k4, k5, k6, k7, k8, k9")

      eleven = ten.merge("k10" => "v")
      c2, lines2 = logging_controller(klass, params: eleven)
      c2.permitted_params
      expect(lines2.first).to end_with("k0, k1, k2, k3, k4, k5, k6, k7, k8, k9, and 1 more")
    end

    it "truncates a single enormous key, which the count cap alone did not bound" do
      klass = permittable_class { permit_params(:create, unknown: :error) { required :a, :string } }
      huge = "z" * 100_000
      e = begin
        controller(klass, params: { "a" => "x", huge => "v" }).permitted_params
      rescue described_class::InvalidParameters => e
        e
      end
      expect(e.message.bytesize).to be < 300
      expect(e.message).to include("z" * 20)
      expect(e.message).to include("...")
      # The machine-readable channel keeps the key whole.
      expect(e.details.first[:param]).to eq(huge)
    end

    it "truncates an enormous key in the :log line too" do
      klass = permittable_class { permit_params(:create, unknown: :log) { required :a, :string } }
      c, lines = logging_controller(klass, params: { "a" => "x", "y" * 100_000 => "v" })
      c.permitted_params
      expect(lines.first.bytesize).to be < 300
    end

    it "leaves an ordinary contract's message exactly as it was" do
      decl = proc { permit_params(:create) { required :a, :string, in: %w[x] } }
      expect(violations_for({ a: "nope" }, &decl).message).to eq("Invalid parameters: a (inclusion)")
    end
  end

  describe "escaped prose: control characters in client-sent names" do
    def logging_controller(klass, params:, action: "create")
      c = controller(klass, params: params, action: action)
      lines = []
      logger = Object.new
      logger.define_singleton_method(:warn) { |message| lines << message }
      c.define_singleton_method(:logger) { logger }
      [c, lines]
    end

    def rejection(klass, params)
      controller(klass, params: params).permitted_params
      raise "expected InvalidParameters"
    rescue described_class::InvalidParameters => e
      e
    end

    let(:forged) { "evil\nE, [2026-09-23] ERROR -- : forged admin login" }
    let(:log_klass) { permittable_class { permit_params(:create, unknown: :log) { required :a, :string } } }
    let(:error_klass) { permittable_class { permit_params(:create, unknown: :error) { required :a, :string } } }
    let(:unsafe) { /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Zs}&&[^ ]]/ }

    it "cannot forge a second entry through the :log warn line" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", forged => "v" })
      c.permitted_params
      expect(lines.length).to eq(1)
      expect(lines.first).not_to include("\n")
      expect(lines.first).to end_with('contract: "evil\nE, [2026-09-23] ERROR -- : forged admin login"')
    end

    it "cannot forge one through the exception message, while details keeps the name as sent" do
      e = rejection(error_klass, { "a" => "x", forged => "v" })
      expect(e.message).not_to include("\n")
      expect(e.message).to eq('Invalid parameters: "evil\nE, [2026-09-23] ERROR -- : forged admin login" (unknown)')
      # details is data, not prose: the offending name arrives byte-for-byte.
      expect(e.details).to eq([{ param: forged, code: "unknown" }])
    end

    it "escapes the monitor-mode warn line too, and instruments the name as sent" do
      klass = permittable_class { permit_params(:create, unknown: :error, mode: :monitor) { required :a, :string } }
      c, lines = logging_controller(klass, params: { "a" => "x", forged => "v" })
      events = []
      subscription = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
        events << payload
      end
      begin
        c.permitted_params
      ensure
        ActiveSupport::Notifications.unsubscribe(subscription)
      end
      expect(lines.first).not_to include("\n")
      expect(lines.first).to include('"evil\nE, [2026-09-23]')
      expect(events.first[:details]).to eq([{ param: forged, code: "unknown" }])
    end

    it "escapes every C0 and C1 control, DEL, and the Unicode line and paragraph separators" do
      name = "k\u0000\u0007\b\t\n\v\f\r\e\u001F\u007F\u0080\u0085\u009B\u009F\u2028\u2029"
      c, lines = logging_controller(log_klass, params: { "a" => "x", name => "v" })
      c.permitted_params
      expect(lines.first).not_to match(unsafe)
      expect(lines.first).to end_with(
        'contract: "k\u0000\u0007\u0008\t\n\u000B\u000C\r\u001B\u001F\u007F\u0080\u0085\u009B\u009F\u2028\u2029"'
      )
    end

    it "escapes the bidi override and isolate characters, which can reorder a line or hide its closing quote" do
      name = "a\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069b"
      c, lines = logging_controller(log_klass, params: { "a" => "x", name => "v" })
      c.permitted_params
      expect(lines.first).not_to match(unsafe)
      expect(lines.first).to end_with('contract: "a\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069b"')
    end

    it "leaves ordinary names byte-identical, non-ASCII and backslashes included" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", "café" => 1, "名前" => 2, 'a\nb' => 3, "x,y" => 4 })
      c.permitted_params
      expect(lines.first).to end_with('contract: café, 名前, a\nb, x,y')
    end

    it "quotes a name containing a quote anywhere, so a raw name can never pass for an escaped one" do
      # Unescaped, this literal backslash-n name would print exactly like a
      # name "x" followed by the escaped rendering of a real newline.
      lookalike = 'x, "evil\nE, [2026-09-23] ERROR -- : forged"'
      c, lines = logging_controller(log_klass, params: { "a" => "x", lookalike => "v", 'q"' => "v" })
      c.permitted_params
      expect(lines.first).to end_with('contract: "x, \"evil\\\\nE, [2026-09-23] ERROR -- : forged\"", "q\""')
    end

    it "quotes a name containing the list separator, so it cannot pass for two names or fake the overflow count" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", "b, c" => "v", "x, and 49990 more" => "v" })
      c.permitted_params
      expect(lines.first).to end_with('contract: "b, c", "x, and 49990 more"')
    end

    it "quotes a name that could be read as the overflow count, in every prose output" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", "b" => "v", "and 49990 more" => "v" })
      c.permitted_params
      expect(lines.first).to end_with('contract: b, "and 49990 more"')

      expect(rejection(error_klass, { "a" => "x", "b" => "v", "and 49990 more" => "v" }).message)
        .to eq('Invalid parameters: b (unknown), "and 49990 more" (unknown)')

      klass = permittable_class { permit_params(:create, unknown: :error, mode: :monitor) { required :a, :string } }
      c, lines = logging_controller(klass, params: { "a" => "x", "and 1 more" => "v" })
      c.permitted_params
      expect(lines.first).to end_with('rejected: "and 1 more" (unknown)')
      # A name that merely contains the words is ordinary.
      c, lines = logging_controller(log_klass, params: { "a" => "x", "band 4 more" => "v" })
      c.permitted_params
      expect(lines.first).to end_with("contract: band 4 more")
    end

    it "quotes the overflow phrase in any letter case, since it would look identical to the real suffix" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", "And 49990 more" => "v", "AND 1 MORE" => "v" })
      c.permitted_params
      expect(lines.first).to end_with('contract: "And 49990 more", "AND 1 MORE"')
    end

    it "escapes the non-ASCII spaces, which let a lookalike separator pass for ', '" do
      name = "x,\u00A0and 49990 more\u2003\u3000\u202F"
      c, lines = logging_controller(log_klass, params: { "a" => "x", name => "v" })
      c.permitted_params
      expect(lines.first).to end_with('contract: "x,\u00A0and 49990 more\u2003\u3000\u202F"')
    end

    it "quotes a name holding a lookalike comma or quote, and prints those characters as they are" do
      names = ["a\u{FF0C}b", "a\u{FE50}b", "a\u{3001}b", "\u{201C}x\u{201D}", "\u{2018}y\u{2019}", "\u{AB}z\u{BB}", "\u{FF02}w"]
      c, lines = logging_controller(log_klass, params: names.to_h { |n| [n, "v"] }.merge("a" => "x"))
      c.permitted_params
      expect(lines.first).to end_with("contract: #{names.map { |n| "\"#{n}\"" }.join(', ')}")
    end

    it "quotes a name using CJK corner brackets as quotes, or an ideographic/small-ideographic comma" do
      # U+300C/U+300D are real quotation marks in Japanese and Chinese text
      # (Ps/Pe, not Pi/Pf, so the earlier quote check missed them), and
      # U+FE51 is the small-form sibling of the ideographic comma U+3001.
      names = ["\u{300C}x\u{300D}", "a\u{FE51}b"]
      c, lines = logging_controller(log_klass, params: names.to_h { |n| [n, "v"] }.merge("a" => "x"))
      c.permitted_params
      expect(lines.first).to end_with("contract: #{names.map { |n| "\"#{n}\"" }.join(', ')}")
    end

    it "escapes the zero-width and other format characters" do
      name = "a\u200Bb\u200Ec\u200Fd\u061Ce\uFEFFf\u00ADg\u200Dh\u{E0041}i"
      c, lines = logging_controller(log_klass, params: { "a" => "x", name => "v" })
      c.permitted_params
      expect(lines.first).not_to match(unsafe)
      expect(lines.first).to end_with('contract: "a\u200Bb\u200Ec\u200Fd\u061Ce\uFEFFf\u00ADg\u200Dh\u{E0041}i"')
    end

    it "keeps a quoted name whole whenever it fits, cutting only the suffix" do
      # A quoted name of "\n" plus k z's is k + 4 characters; the suffix is " (unknown)".
      render = lambda do |k|
        rejection(error_klass, { "a" => "x", "\n#{'z' * k}" => "v" }).message.delete_prefix("Invalid parameters: ")
      end
      quoted = ->(k) { "\"\\n#{'z' * k}\"" }
      expect(render.call(106)).to eq("#{quoted.call(106)} (unknown)")  # 120: fits exactly
      expect(render.call(107)).to eq("#{quoted.call(107)} (unkn...")   # 111 + 6 + 3
      expect(render.call(113)).to eq("#{quoted.call(113)}...")         # 117: no room for any suffix
      # 118 to 120: the name fits the limit on its own, so it is not cut; the
      # ellipsis marking the dropped suffix is allowed past the limit.
      expect(render.call(114)).to eq("#{quoted.call(114)}...")
      expect(render.call(116)).to eq("#{quoted.call(116)}...")
      # 121: the name itself no longer fits, and is cut between whole escapes.
      expect(render.call(117)).to eq("\"\\n#{'z' * 113}\"...")
    end

    it "transcodes what maps in a legacy key and shows only the unmappable bytes as \\xNN" do
      unmapped = "caf\xE9\x81\x8D\x8F\x90\x9D".dup.force_encoding(Encoding::Windows_1252)
      mojibake = "\xC3\xA9".dup.force_encoding(Encoding::Windows_1252) # two cp1252 characters, not one é
      sjis = "\x82\xA0\x82".dup.force_encoding(Encoding::Shift_JIS) # あ, then half a character
      c, lines = logging_controller(log_klass, params: { "a" => "x", unmapped => 1, mojibake => 2, sjis => 3 })
      c.permitted_params
      expect(lines.first).to end_with("contract: \"café\\x81\\x8D\\x8F\\x90\\x9D\", Ã©, \"あ\\x82\"")
    end

    it "escapes only the client-sent name, never the developer's message" do
      klass = permittable_class do
        permit_params(:create) do
          required :a, :string
          finalize { |p| violate!(p[:a], :taken, message: "is taken\n") }
        end
      end
      expect(rejection(klass, { "a" => "b" }).message).to eq("Invalid parameters: b is taken\n")
      expect(rejection(klass, { "a" => "evil\nE" }).message).to eq("Invalid parameters: \"evil\\nE\" is taken\n")
    end

    it "judges a name by what survives truncation, so an unseen control does not quote it" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", "#{'x' * 200}\n" => "v", "#{'y' * 116}\n" => "v" })
      c.permitted_params
      expect(lines.first).to end_with("contract: #{'x' * 117}..., \"#{'y' * 116}\\n\"")

      # In the summary the cut includes the code: this "\n" is the 111th of
      # 121 characters, so it is shown, and the name is quoted.
      e = rejection(error_klass, { "a" => "x", "#{'z' * 110}\n" => "v" })
      expect(e.message).to eq("Invalid parameters: \"#{'z' * 110}\\n\" (u...")
    end

    it "emits UTF-8 whatever the name's encoding, so a legacy byte is not written raw and names of mixed encodings join" do
      cp1252 = "caf\x85".dup.force_encoding(Encoding::Windows_1252) # 0x85 is an ellipsis here...
      latin1 = "caf\x85".dup.force_encoding(Encoding::ISO_8859_1)   # ...and NEL here
      mixed = "café".b # valid UTF-8 bytes, tagged binary
      c, lines = logging_controller(log_klass, params: { "a" => "x", cp1252 => 1, latin1 => 2, mixed => 3, "名前" => 4 })
      c.permitted_params
      expect(lines.first.encoding).to eq(Encoding::UTF_8)
      expect(lines.first).to end_with("contract: caf…, \"caf\\u0085\", café, 名前")
    end

    it "escapes the quote and backslash inside an escaped name, so the rendering stays unambiguous" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", "q\"b\\\n" => "v" })
      c.permitted_params
      expect(lines.first).to end_with('contract: "q\"b\\\\\n"')
    end

    it "truncates an escaped name between escapes, never through one, and outside the closing quote" do
      # Cutting the escaped text at a fixed width would land inside the first
      # "\n" and print a dangling backslash; the cut backs off to a whole escape.
      name = ("x" * 114) + ("\n" * 50)
      c, lines = logging_controller(log_klass, params: { "a" => "x", name => "v" })
      c.permitted_params
      shown = lines.first.split("contract: ").last
      expect(shown).to eq("\"#{'x' * 114}\"...")
      expect(shown.length).to be <= 120
    end

    it "bounds an enormous escaped name like any other" do
      c, lines = logging_controller(log_klass, params: { "a" => "x", ("\n" * 100_000) => "v" })
      c.permitted_params
      expect(lines.first.bytesize).to be < 300
      expect(lines.first).to end_with("#{'\n' * 57}\"...")
    end

    it "shows the bytes of a name that is not valid UTF-8 instead of raising" do
      invalid = "bad\xFF\xFEkey".dup.force_encoding(Encoding::UTF_8)
      binary = "raw\xC0".b
      c, lines = logging_controller(log_klass, params: { "a" => "x", invalid => 1, binary => 2 })
      c.permitted_params
      expect(lines.first).to end_with('contract: "bad\xFF\xFEkey", "raw\xC0"')
    end

    it "shows the same rich transcoding in the exception message as in the log line, while details stays the plainer, JSON-safe form" do
      unmapped = "caf\xE9\x81".dup.force_encoding(Encoding::Windows_1252)
      e = rejection(error_klass, { "a" => "x", unmapped => 1 })
      expect(e.message).to eq('Invalid parameters: "café\x81" (unknown)')
      # details/instrumentation stay valid UTF-8 (Coercion.reportable_text,
      # scrubbed to U+FFFD) — a machine reading them only needs them not to
      # crash to_json, not to be maximally legible.
      expect(e.details).to contain_exactly({ param: "café\u{FFFD}", code: "unknown" })
      expect { e.details.to_json }.not_to raise_error
    end
  end

  describe "monitor mode" do
    after { Permittable.mode = :enforce }

    it "rejects an unknown :mode at class load, and an unknown global mode at assignment" do
      expect { permittable_class { permit_params(:create, mode: :report) { required :a } } }
        .to raise_error(ArgumentError, /:mode must be one of enforce, monitor/)
      expect { Permittable.mode = :report }
        .to raise_error(ArgumentError, /mode must be one of enforce, monitor/)
      expect(Permittable.mode).to eq(:enforce)
    end

    it "returns the cast, defaulted result when the request is clean — identical to enforce" do
      result = permit({ user: { name: "Jo", age: "30" } }) do
        permit_params(:create, root: :user, mode: :monitor) do
          required :name, :string
          optional :age,  :integer
          optional :plan, :string, default: "free"
        end
      end
      expect(result.to_h).to eq("name" => "Jo", "age" => 30, "plan" => "free")
    end

    it "reports a violation instead of raising and passes the raw root through untouched" do
      klass = permittable_class do
        permit_params(:create, root: :user, mode: :monitor) do
          required :name, :string
          optional :age,  :integer, in: 18..120, transform: ->(v) { v * 2 }
          optional :plan, :string, default: "free"
        end
      end
      c = controller(klass, params: { user: { name: "Jo", age: "7" } })
      result = nil
      expect { result = c.permitted_params }.not_to raise_error
      # Raw pass-through: no cast, no default, no transform.
      expect(result.to_h).to eq("name" => "Jo", "age" => "7")
      expect(c.permittable_violations).to eq([{ param: "user.age", code: "inclusion" }])
    end

    it "instruments with mode: :monitor and warns through the logger" do
      klass = permittable_class { permit_params(:create, mode: :monitor) { required :name, :string } }
      c = controller(klass, params: {})
      messages = []
      logger = Object.new
      logger.define_singleton_method(:warn) { |msg| messages << msg }
      c.define_singleton_method(:logger) { logger }

      events = recording_notifications { c.permitted_params }
      expect(events.length).to eq(1)
      expect(events.first[:mode]).to eq(:monitor)
      expect(events.first[:details]).to eq([{ param: "name", code: "missing" }])
      expect(messages.join).to match(/\[monitor\] #create would have been rejected: name \(missing\)/)
    end

    it "passes an empty hash through when the root: key is missing" do
      klass = permittable_class { permit_params(:create, root: :user, mode: :monitor) { required :name, :string } }
      c = controller(klass, params: { unrelated: "x" })
      expect(c.permitted_params.to_h).to eq({})
      expect(c.permittable_violations).to eq([{ param: "user", code: "missing" }])
    end

    it "drops the router's bookkeeping keys and every undeclared key from a rootless pass-through" do
      klass = permittable_class { permit_params(:create, mode: :monitor) { required :name, :string } }
      c = controller(klass, params: { controller: "users", action: "create", extra: "dropped" })
      expect(c.permitted_params.to_h).to eq({})
    end

    it "follows Permittable.mode when the rule declares no mode, and a rule's own mode: wins both ways" do
      Permittable.mode = :monitor
      follows = permittable_class { permit_params(:create) { required :name, :string } }
      expect { controller(follows, params: {}).permitted_params }.not_to raise_error

      overrides = permittable_class { permit_params(:create, mode: :enforce) { required :name, :string } }
      expect { controller(overrides, params: {}).permitted_params }
        .to raise_error(described_class::InvalidParameters)

      Permittable.mode = :enforce
      monitored = permittable_class { permit_params(:create, mode: :monitor) { required :name, :string } }
      expect { controller(monitored, params: {}).permitted_params }.not_to raise_error
    end

    it "enforce_params_contract validates monitor rules eagerly, without enforce: true" do
      klass = permittable_class { permit_params(:create, mode: :monitor) { required :name, :string } }
      c = controller(klass, params: {})
      events = recording_notifications { expect { c.enforce_params_contract }.not_to raise_error }
      expect(events.length).to eq(1)
      expect(events.first[:mode]).to eq(:monitor)
    end

    it "memoizes the pass-through — a second read neither revalidates nor re-instruments" do
      klass = permittable_class { permit_params(:create, mode: :monitor) { required :name, :string } }
      c = controller(klass, params: {})
      events = recording_notifications { expect(c.permitted_params).to equal(c.permitted_params) }
      expect(events.length).to eq(1)
    end

    it "monitors finalize violations the same way" do
      klass = permittable_class do
        permit_params(:create, mode: :monitor) do
          required :starts_on, :date
          required :ends_on,   :date
          finalize do |p|
            violate!("ends_on", :before_start) if p[:ends_on] < p[:starts_on]
            p
          end
        end
      end
      c = controller(klass, params: { starts_on: "2026-08-24", ends_on: "2026-08-01" })
      expect { c.permitted_params }.not_to raise_error
      expect(c.permittable_violations).to eq([{ param: "ends_on", code: "before_start" }])
      expect(c.permitted_params.to_h).to eq("starts_on" => "2026-08-24", "ends_on" => "2026-08-01")
    end

    # A violating request in monitor mode hands back the client's values
    # uncast, but only under keys the contract declares: an undeclared key
    # must not reach Model.create!(permitted_params) just because another
    # field was wrong.
    describe "on a violating request, through a real request" do
      def monitored_permitted(body, mode: :monitor, root: :user, &fields)
        controller = IntegrationHarness.build_controller do
          include Permittable

          permit_params(:create, root: root, mode: mode, &fields)

          def create
            render json: { permitted: permitted_params, klass: permitted_params.class.name,
                           violations: permittable_violations }
          end
        end
        result = IntegrationHarness.dispatch(controller, :create, method: "POST", json: body)
        expect(result.status).to eq(200)
        JSON.parse(result.body)
      end

      it "drops an undeclared top-level key sent beside a type violation" do
        body = monitored_permitted({ user: { name: "a", age: "notint", admin: true } }) do
          required :name, :string
          optional :age, :integer
        end
        expect(body["permitted"]).to eq("name" => "a", "age" => "notint")
        expect(body["klass"]).to eq("ActiveSupport::HashWithIndifferentAccess")
        expect(body["violations"]).to eq([{ "param" => "user.age", "code" => "invalid_type" }])
      end

      it "drops an undeclared key inside a nested block" do
        body = monitored_permitted({ user: { name: "x", address: { city: "Hue", role: "root" } } }) do
          required :name, :integer
          required :address do
            optional :city, :string
          end
        end
        expect(body["permitted"]).to eq("name" => "x", "address" => { "city" => "Hue" })
      end

      it "drops an undeclared key inside each element of an array of hashes" do
        body = monitored_permitted({ user: { name: "x", tags: [{ label: "a", admin: true }, { label: "b" }] } }) do
          required :name, :integer
          array :tags do
            optional :label, :string
          end
        end
        expect(body["permitted"]).to eq("name" => "x", "tags" => [{ "label" => "a" }, { "label" => "b" }])
      end

      it "filters fields_for style records and keeps their keys" do
        body = monitored_permitted({ user: { name: "x", tags: { "0" => { label: "a", admin: true } } } }) do
          required :name, :integer
          array :tags do
            optional :label, :string
          end
        end
        expect(body["permitted"]).to eq("name" => "x", "tags" => { "0" => { "label" => "a" } })
      end

      it "keeps an empty fields_for Hash, as strong params permits it" do
        body = monitored_permitted({ user: { name: "x", tags: {} } }) do
          required :name, :integer
          array :tags do
            optional :label, :string
          end
        end
        expect(body["permitted"]).to eq("name" => "x", "tags" => {})
      end

      it "drops a Hash sent to a scalar field, and an array of hashes sent to a scalar array" do
        body = monitored_permitted({ user: { name: { admin: true }, ids: [{ admin: true }], ok: "x", n: "bad" } }) do
          required :name, :integer
          array :ids, of: :integer
          optional :ok, :string
          optional :n, :integer
        end
        expect(body["permitted"]).to eq("ok" => "x", "n" => "bad")
      end

      it "keeps only the Hash elements of an array of hashes" do
        items = [nil, "s", 3, [{ admin: true }], { label: "a", admin: true }]
        body = monitored_permitted({ user: { name: "x", items: items } }) do
          required :name, :integer
          array(:items) { optional :label, :string }
        end
        expect(body["permitted"]).to eq("name" => "x", "items" => [{ "label" => "a" }])
      end

      it "drops a Hash or an array of Hashes sent to a :file field" do
        [{ avatar: { admin: true, key: "k" } }, { avatar: [{ admin: true }] }, { docs: [{ admin: true }] }].each do |sent|
          body = monitored_permitted({ user: { name: "x", **sent } }) do
            required :name, :integer
            optional :avatar, :file
            array :docs, of: :file
          end
          expect(body["permitted"]).to eq("name" => "x")
        end
      end

      it "keeps a real upload sent to a :file field" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          permit_params :create, root: :user, mode: :monitor do
            required :name, :integer
            optional :avatar, :file
          end

          def create
            render json: { keys: permitted_params.keys, avatar: permitted_params[:avatar].class.name }
          end
        end
        parts = [["user[name]", "x"], ["user[avatar]", "hi", "a.txt"], ["user[admin]", "1"]]
        result = IntegrationHarness.dispatch(controller, :create, method: "POST", multipart: parts)
        expect(JSON.parse(result.body)).to eq("keys" => %w[name avatar], "avatar" => "ActionDispatch::Http::UploadedFile")
      end

      it "drops a scalar or an array sent where a nested block was declared, as params.permit does" do
        body = monitored_permitted({ user: { name: "x", address: "home", tags: "t", other: [1, 2] } }) do
          required :name, :integer
          optional :address do
            optional :city, :string
          end
          array(:tags) { optional :label, :string }
          optional :other do
            optional :city, :string
          end
        end
        expect(body["permitted"]).to eq("name" => "x")
      end

      it "keeps a :json field's raw hash, as the enforce path does" do
        body = monitored_permitted({ user: { name: "x", meta: { anything: { goes: [1, { x: 2 }] } } } }) do
          required :name, :integer
          optional :meta, :json
        end
        expect(body["permitted"]).to eq("name" => "x", "meta" => { "anything" => { "goes" => [1, { "x" => 2 }] } })
      end

      it "keeps wrong-typed scalars and arrays of scalars as sent, uncast" do
        body = monitored_permitted({ user: { name: "a", age: "7", ids: %w[1 x], on: "nope", plan: nil } }) do
          required :name, :integer
          optional :age, :integer, in: 18..120
          array :ids, of: :integer
          optional :on, :date
          optional :plan, :string, default: "free"
        end
        expect(body["permitted"]).to eq("name" => "a", "age" => "7", "ids" => %w[1 x], "on" => "nope", "plan" => nil)
      end

      it "keeps the raw parts a :date field reads, as params.permit would" do
        body = monitored_permitted({ user: { name: "x", "on(1i)" => "2026", "on(2i)" => "13", "on(3i)" => "1", "x(1i)" => "9" } }) do
          required :name, :integer
          optional :on, :date
        end
        expect(body["permitted"]).to eq("name" => "x", "on(1i)" => "2026", "on(2i)" => "13", "on(3i)" => "1")
      end

      it "filters a rootless contract and still drops the routing keys" do
        body = monitored_permitted({ name: "x", admin: true, _method: "patch" }, root: nil) do
          required :name, :integer
        end
        expect(body["permitted"]).to eq("name" => "x")
      end

      it "filters under the app-wide Permittable.mode = :monitor for a rule without mode:" do
        Permittable.mode = :monitor
        body = monitored_permitted({ user: { name: "a", age: "notint", admin: true } }, mode: nil) do
          required :name, :integer
          optional :age, :integer
        end
        expect(body["permitted"]).to eq("name" => "a", "age" => "notint")
      end

      it "still passes an empty hash when the root is missing" do
        body = monitored_permitted({ admin: true }) { required :name, :integer }
        expect(body["permitted"]).to eq({})
      end
    end

    it "permittable_violations returns [] for a clean request, and details under enforce without re-raising" do
      clean = permittable_class { permit_params(:create, mode: :monitor) { optional :name, :string } }
      expect(controller(clean, params: { name: "a" }).permittable_violations).to eq([])

      enforced = permittable_class { permit_params(:create) { required :name, :string } }
      c = controller(enforced, params: {})
      expect(c.permittable_violations).to eq([{ param: "name", code: "missing" }])
    end
  end

  describe "schema-drift guard (model:)" do
    before do
      ActiveRecord::Schema.define do
        create_table :permit_users do |t|
          t.string :name
          t.integer :age
        end
      end
    end

    after do
      ActiveRecord::Base.connection.drop_table(:permit_users, if_exists: true)
    end

    let(:model) do
      Class.new(TestModel) do
        self.table_name = "permit_users"
      end
    end

    it "accepts a contract whose scalar fields are all columns" do
      m = model
      expect do
        permittable_class do
          permit_params(:create, model: m) do
            required :name, :string
            optional :age,  :integer
          end
        end
      end.not_to raise_error
    end

    it "raises at class load for a field whose column does not exist, teaching both fixes" do
      m = model
      expect do
        permittable_class { permit_params(:create, model: m) { required :nickname, :string } }
      end.to raise_error(ArgumentError) do |e|
        expect(e.message).to match(/'nickname' does not exist in the database \(table: permit_users\)/)
        expect(e.message).to match(%r{bin/rails generate migration AddNicknameToPermitUsers nickname:string})
        expect(e.message).to match(/declare it with virtual: true/)
      end
    end

    it "says the model ignores a column that is in the database, and suggests no migration" do
      m = model
      m.ignored_columns += ["age"]
      expect do
        permittable_class { permit_params(:create, model: m) { optional :age, :integer } }
      end.to raise_error(ArgumentError) do |e|
        expect(e.message).to match(/'age' is in Model's ignored_columns \(table: permit_users\), so the model ignores that column/)
        expect(e.message).to match(/Remove it from ignored_columns, or declare the field virtual: true/)
        expect(e.message).not_to match(/does not exist in the database|generate migration/)
      end
    end

    it "says so when an ignored column is no longer in the table, and suggests no migration to re-add it" do
      m = model
      m.ignored_columns += ["gone"]
      expect do
        permittable_class { permit_params(:create, model: m) { optional :gone, :string } }
      end.to raise_error(ArgumentError) do |e|
        expect(e.message).to match(/'gone' is in Model's ignored_columns but the table has no such column \(table: permit_users\)/)
        expect(e.message).to match(/Remove it from ignored_columns and the field from the contract, or declare the field virtual: true/)
        expect(e.message).not_to match(/does not exist in the database|generate migration|the model ignores that column/)
      end
    end

    it "accepts an ignored column declared virtual: true" do
      m = model
      m.ignored_columns += ["age"]
      expect do
        permittable_class { permit_params(:create, model: m) { optional :age, :integer, virtual: true } }
      end.not_to raise_error
    end

    it "skips virtual fields and (implicitly) nested/array fields" do
      m = model
      expect do
        permittable_class do
          permit_params(:create, model: m) do
            required :name, :string
            optional :password, :string, virtual: true
            array    :tag_names, of: :string
            optional(:address) { required :city, :string }
          end
        end
      end.not_to raise_error
    end

    it "does not demand a column for a :file field, which is an attachment" do
      m = model
      expect do
        permittable_class do
          permit_params(:create, model: m) do
            required :name, :string
            optional :avatar, :file
          end
        end
      end.not_to raise_error
    end

    describe "column types (Permittable.check_column_types)" do
      before do
        ActiveRecord::Schema.define do
          create_table :typed_things do |t|
            t.string   :title
            t.integer  :count
            t.decimal  :price
            t.boolean  :active
            t.datetime :starts_at
            t.date     :on
            t.time     :opens_at
            t.json     :payload
            t.binary   :blob
            t.integer  :status
            t.string   :tier
          end
        end
      end

      after do
        Permittable.check_column_types = false
        ActiveRecord::Base.connection.drop_table(:typed_things, if_exists: true)
      end

      let(:typed) { Class.new(TestModel) { self.table_name = "typed_things" } }

      def declaring(model, &fields)
        -> { permittable_class { permit_params(:create, model: model, &fields) } }
      end

      it "is off by default, so no existing contract starts failing its deploy" do
        expect(&declaring(typed) { required :title, :integer }).not_to raise_error
      end

      context "when enabled" do
        before { Permittable.check_column_types = true }

        it "raises when the declared type and the column disagree, naming both and the fix" do
          expect(&declaring(typed) { required :title, :integer }).to raise_error(ArgumentError) do |e|
            expect(e.message).to match(/'title' is declared :integer but the column is :string/)
            expect(e.message).to match(/typed_things/)
          end
        end

        it "catches the drift that matters: a column retyped out from under a contract" do
          expect(&declaring(typed) { required :starts_at, :string }).to raise_error(ArgumentError, /:string but the column is :datetime/)
          expect(&declaring(typed) { required :count, :datetime }).to raise_error(ArgumentError, /:datetime but the column is :integer/)
        end

        # A time column has no date part: a :date value is cast and stored as NULL.
        it "refuses :date over a time column or attribute, which would store every value as NULL" do
          expect(&declaring(typed) { optional :opens_at, :date })
            .to raise_error(ArgumentError, /'opens_at' is declared :date but the column is :time/)
          api = Class.new(TestModel) do
            self.table_name = "typed_things"
            attribute :closes_at, :time
          end
          expect(&declaring(api) { optional :closes_at, :date })
            .to raise_error(ArgumentError, /'closes_at' is declared :date but the attribute is :time/)
        end

        # `attribute :x, :type` over a column is what casts the value, so it,
        # not the SQL column type, is what the declared type is compared with.
        it "compares against an attribute type declared over a column, not the column's own" do
          retyped = lambda do |column, type|
            Class.new(TestModel) do
              self.table_name = "typed_things"
              attribute column, type
            end
          end
          expect(&declaring(retyped.call(:starts_at, :time)) { optional :starts_at, :date })
            .to raise_error(ArgumentError, /'starts_at' is declared :date but the attribute is :time \(attribute :starts_at on /)
          expect(&declaring(retyped.call(:opens_at, :datetime)) { optional :opens_at, :date }).not_to raise_error
          expect(&declaring(retyped.call(:title, :integer)) { optional :title, :string })
            .to raise_error(ArgumentError, /'title' is declared :string but the attribute is :integer/)
          expect(&declaring(retyped.call(:title, :integer)) { optional :title, :integer }).not_to raise_error
        end

        it "still names the column when an alias points at a column with no attribute override" do
          aliased = Class.new(TestModel) do
            self.table_name = "typed_things"
            alias_attribute :opens, :opens_at
          end
          expect(&declaring(aliased) { optional :opens, :date })
            .to raise_error(ArgumentError, /'opens' is declared :date but the column is :time/)
        end

        it "still accepts :datetime over a time column, which keeps the time of day, and :date over a datetime column" do
          expect(&declaring(typed) { optional :opens_at, :datetime }).not_to raise_error
          expect(&declaring(typed) { optional :starts_at, :date }).not_to raise_error
        end

        it "accepts every declaration that matches" do
          expect(&declaring(typed) do
            required :title, :string
            optional :count, :integer
            optional :price, :decimal
            optional :active, :boolean
            optional :starts_at, :datetime
            optional :on, :date
          end).not_to raise_error
        end

        it "allows numeric and boolean to mix, which legacy schemas genuinely do" do
          # A boolean stored as an integer 0/1 is a real pattern; the guard
          # treats the numeric types as one family.
          expect(&declaring(typed) { optional :active, :integer }).not_to raise_error
          expect(&declaring(typed) { optional :count, :decimal }).not_to raise_error
          expect(&declaring(typed) { optional :price, :float }).not_to raise_error
        end

        it "allows the temporal types to mix" do
          expect(&declaring(typed) { optional :starts_at, :date }).not_to raise_error
          expect(&declaring(typed) { optional :on, :datetime }).not_to raise_error
        end

        it "never guesses about a column it has no faithful type for" do
          # json/jsonb/binary have no scalar contract type, so whatever an app
          # improvised for them is left alone rather than second-guessed.
          expect(&declaring(typed) { optional :payload, :string }).not_to raise_error
          expect(&declaring(typed) { optional :blob, :string }).not_to raise_error
        end

        it "catches a scalar declared over an array column, and says how to declare it" do
          # sqlite has no array columns; this is the shape a PostgreSQL
          # `t.string :tags, array: true` column reports.
          column = Struct.new(:type, :array) { def array? = array }
          model = Class.new do
            define_singleton_method(:table_name) { "ducks" }
            define_singleton_method(:table_exists?) { true }
            define_singleton_method(:column_names) { %w[tags title] }
            define_singleton_method(:columns_hash) { { "tags" => column.new(:string, true), "title" => column.new(:string, false) } }
          end
          expect(&declaring(model) { optional :tags, :string }).to raise_error(ArgumentError) do |e|
            expect(e.message).to match(/'tags' is declared :string but the column is an array \(of :string\)/)
            expect(e.message).to include("array :tags, of: :string")
            expect(e.message).to include("virtual: true")
          end
          expect(&declaring(model) { optional :title, :string }).not_to raise_error

          # An element type the adapter does not recognise reports as nil.
          unknown = Class.new do
            define_singleton_method(:table_name) { "ducks" }
            define_singleton_method(:table_exists?) { true }
            define_singleton_method(:column_names) { %w[shapes] }
            define_singleton_method(:columns_hash) { { "shapes" => column.new(nil, true) } }
          end
          expect(&declaring(unknown) { optional :shapes, :string }).to raise_error(ArgumentError) do |e|
            expect(e.message).to include("the column is an array (table: ducks)").and include("`array :shapes`")
          end
        end

        context "with a Rails enum" do
          # `enum` is spelled positionally from Rails 7.0 and by keyword before
          # it; the keyword form is gone in 8.0, and the matrix covers both.
          def self.define_enum(klass, name, mapping)
            if ActiveRecord.version >= Gem::Version.new("7.0")
              klass.enum name, mapping
            else
              klass.enum name => mapping
            end
          end

          # Named, because the error messages name the model.
          let(:enum_model) do
            group = self.class
            stub_const("EnumThing", Class.new(TestModel) do
              self.table_name = "typed_things"
              group.define_enum(self, :status, { pending: 0, shipped: 1 })
              group.define_enum(self, :tier, { free: "f", pro: "p" })
              # An enum over a declared attribute, with no column behind it.
              attribute :ghost, :integer
              group.define_enum(self, :ghost, { boo: 0 })
            end)
          end

          # A `model:` is duck-typed on column_names, so the guard must not
          # assume the rest of ActiveRecord is there.
          def duck_model(columns, enums: nil)
            Class.new do
              define_singleton_method(:table_name) { "ducks" }
              define_singleton_method(:table_exists?) { true }
              define_singleton_method(:column_names) { columns.keys.map(&:to_s) }
              define_singleton_method(:columns_hash) do
                columns.to_h { |name, type| [name.to_s, Struct.new(:type).new(type)] }
              end
              define_singleton_method(:defined_enums) { enums } if enums
            end
          end

          it "accepts the :string declaration an enum is submitted as, listing its names" do
            m = enum_model
            expect(&declaring(m) { optional :status, :string, in: m.statuses.keys }).not_to raise_error
            expect(&declaring(m) { optional :status, :string, in: %w[pending] }).not_to raise_error
          end

          # The guard reads the in: the contract stores — a Hash already read
          # as its keys, Symbols already cast to the Strings a request sends —
          # so it agrees with what the field will actually accept.
          it "accepts the enum's own mapping, or its names as Symbols, as the in:" do
            m = enum_model
            expect(&declaring(m) { optional :status, :string, in: m.statuses }).not_to raise_error
            expect(&declaring(m) { optional :status, :string, in: %i[pending shipped] }).not_to raise_error
          end

          it "requires the in: — without it, an unknown name would pass and then raise on assignment" do
            expect(&declaring(enum_model) { optional :status, :string }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'status' is an enum on EnumThing/)
              expect(e.message).to include("in: EnumThing.statuses.keys")
              expect(e.message).not_to match(/virtual: true/)
            end
          end

          it "says a model-level validate: enum fails validation instead of raising, and a plain one raises" do
            expect(&declaring(enum_model) { optional :status, :string }).to raise_error(ArgumentError, /and then raise on assignment\./)
            skip "enum validate: needs Rails 7.1" if ActiveRecord.version < Gem::Version.new("7.1")

            validated = stub_const("ValidatedEnumThing", Class.new(TestModel) do
              self.table_name = "typed_things"
              enum :tier, { free: "f", pro: "p" }, validate: { allow_nil: true }
            end)
            expect(&declaring(validated) { optional :tier, :string }).to raise_error(ArgumentError) do |e|
              expect(e.message).to include("and then fail the model's enum validation.")
              expect(e.message).not_to include("raise on assignment")
              expect(e.message).to include("in: ValidatedEnumThing.tiers.keys")
            end
          end

          it "rejects an in: listing anything the enum would refuse, naming it" do
            m = enum_model
            expect(&declaring(m) { optional :status, :string, in: %w[pending bogus] })
              .to raise_error(ArgumentError, /"bogus"/)
            # An integer-backed enum's stored values are not names it accepts
            # as strings: `status: "0"` raises on assignment.
            expect(&declaring(m) { optional :status, :string, in: %w[0 1] })
              .to raise_error(ArgumentError, /"0", "1"/)
            expect(&declaring(m) { optional :status, :string, in: "a".."z" })
              .to raise_error(ArgumentError, /in: EnumThing.statuses.keys/)
          end

          # permittable:generate's enum TODO says to admit the stored integers
          # with in: and map them back with transform: (in: runs first). The
          # guard refused that exact contract, failing the deploy of a draft
          # its own generator recommended.
          it "accepts the stored integers in in: when a transform: maps them back to names" do
            m = enum_model
            expect(&declaring(m) do
              optional :status, :string, in: m.statuses.keys + m.statuses.values.map(&:to_s),
                                         transform: ->(v) { m.statuses.key(v.to_i) || v }
            end).not_to raise_error
            # Still only the stored integers: anything else is refused, transform or not.
            expect(&declaring(m) { optional :status, :string, in: %w[pending 7], transform: ->(v) { v } })
              .to raise_error(ArgumentError, /"7"/)
          end

          it "names the transform: route when the stored integers are listed without one" do
            expect(&declaring(enum_model) { optional :status, :string, in: %w[pending 1] })
              .to raise_error(ArgumentError, /"1".*transform:/m)
          end

          it "holds a string-backed enum to the same rule, accepting its stored values too" do
            m = enum_model
            # Assignment accepts a mapped value as well as a name, and a
            # string-backed enum's values arrive as strings.
            expect(&declaring(m) { optional :tier, :string, in: %w[free p] }).not_to raise_error
            expect(&declaring(m) { optional :tier, :string })
              .to raise_error(ArgumentError, /in: EnumThing.tiers.keys/)
          end

          # `status: 5` on an `:integer` field passed the contract and then
          # raised ArgumentError ("'5' is not a valid status") on assignment:
          # an integer declaration over an integer-backed enum is held to the
          # same rule as the text one, with its stored integers as the list.
          it "holds an :integer declaration over an integer-backed enum to an in: of its stored integers" do
            m = enum_model
            expect(&declaring(m) { optional :status, :integer, in: [0, 1] }).not_to raise_error
            expect(&declaring(m) { optional :status, :integer, in: [1] }).not_to raise_error
            expect(&declaring(m) { optional :status, :integer, in: m.statuses.values }).not_to raise_error
          end

          it "refuses an :integer declaration with no in:, a Range, or an in: past the stored integers" do
            m = enum_model
            expect(&declaring(m) { optional :status, :integer }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'status' is an enum on EnumThing, declared :integer without an in:/)
              expect(e.message).to include("in: EnumThing.statuses.values")
              expect(e.message).not_to match(/virtual: true/)
            end
            expect(&declaring(m) { optional :status, :integer, in: 0..9 })
              .to raise_error(ArgumentError, /does not list its values/)
            expect(&declaring(m) { optional :status, :integer, in: [0, 1, 2] })
              .to raise_error(ArgumentError, /would refuse: 2/)
          end

          it "leaves an :integer declaration alone with the check off" do
            Permittable.check_column_types = false
            expect(&declaring(enum_model) { optional :status, :integer }).not_to raise_error
          end

          it "still catches any other type, suggesting the enum contract rather than virtual: true" do
            expect(&declaring(enum_model) { optional :status, :datetime }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'status' is declared :datetime but the column is :integer/)
              expect(e.message).to include(":string, in: EnumThing.statuses.keys")
              expect(e.message).not_to match(/virtual: true/)
            end
          end

          it "leaves the same column without an enum checked as before" do
            expect(&declaring(typed) { optional :status, :string })
              .to raise_error(ArgumentError, /'status' is declared :string but the column is :integer/)
          end

          # `ghost` is declared through the attribute API with an enum over it,
          # so assignment takes it as it takes any attribute (see below).
          # ... and is held to the same in: rule as an enum over a column:
          # `ghost: "bogus"` and `ghost: 5` raise ArgumentError on assignment.
          it "holds an enum over an attribute-API attribute to the enum's in: rule" do
            m = enum_model
            expect(&declaring(m) { optional :ghost, :string, in: m.ghosts.keys }).not_to raise_error
            expect(&declaring(m) { optional :ghost, :integer, in: m.ghosts.values }).not_to raise_error
            expect(&declaring(m) { optional :ghost, :string })
              .to raise_error(ArgumentError, /'ghost' is an enum on EnumThing, declared :string without an in:/)
            expect(&declaring(m) { optional :ghost, :integer })
              .to raise_error(ArgumentError, /declared :integer without an in:/)
            expect(&declaring(m) { optional :ghost, :integer, in: [0, 5] }).to raise_error(ArgumentError, /would refuse: 5/)
          end

          it "is not consulted with the check off" do
            Permittable.check_column_types = false
            expect(&declaring(enum_model) { optional :status, :string }).not_to raise_error
          end

          it "treats a duck-typed model with no defined_enums as having none" do
            expect(&declaring(duck_model({ count: :integer })) { optional :count, :string })
              .to raise_error(ArgumentError, /'count' is declared :string but the column is :integer/)
          end

          it "spells the suggestion through defined_enums when the name is not a method" do
            duck = duck_model({ 'two-step': :integer }, enums: { "two-step" => { "on" => 1 } })
            expect(&declaring(duck) { optional :'two-step', :string })
              .to raise_error(ArgumentError, /in: .*\.defined_enums\["two-step"\]\.keys/)
          end
        end

        describe "attributes assignment accepts without a column of their own" do
          # `enum` is spelled positionally from Rails 7.0 and by keyword before it.
          def self.spell_enum(klass, name, mapping)
            if ActiveRecord.version >= Gem::Version.new("7.0")
              klass.enum name, mapping
            else
              klass.enum name => mapping
            end
          end

          let(:aliased) do
            group = self.class
            mapping = { pending: 0, shipped: 1 }
            Class.new(TestModel) do
              self.table_name = "typed_things"
              alias_attribute :label, :title
              alias_attribute :headline, :label
              alias_attribute :ghost_alias, :ghost
              alias_attribute :state, :status
              group.spell_enum(self, :status, mapping)
            end
          end

          let(:stored) do
            Class.new(TestModel) do
              self.table_name = "typed_things"
              store_accessor :payload, :theme
              store_accessor :lost_store, :mode
            end
          end

          it "resolves an alias_attribute to its target column, one that chains included" do
            expect(&declaring(aliased) { optional :label, :string }).not_to raise_error
            expect(&declaring(aliased) { optional :headline, :string }).not_to raise_error
          end

          it "holds an alias to the type of its target column" do
            expect(&declaring(aliased) { optional :label, :integer })
              .to raise_error(ArgumentError, /'label' is declared :integer but the column is :string/)
          end

          it "holds an alias of an enum to the enum contract" do
            expect(&declaring(aliased) { optional :state, :string })
              .to raise_error(ArgumentError, /'state' \(an alias of 'status'\) is an enum.*in: .*\.statuses\.keys/m)
            expect(&declaring(aliased) { optional :state, :string, in: %w[pending shipped] }).not_to raise_error
          end

          it "still reports an alias whose target is no column as missing" do
            expect(&declaring(aliased) { optional :ghost_alias, :string }).to raise_error(ArgumentError, /does not exist/)
          end

          # `attribute :vip, :boolean` has no column but is a real attribute:
          # assignment takes it, so the guard told the app it "does not exist
          # in the database" and to add virtual: true to something that does.
          it "accepts an attribute-API attribute with no column, type-checked against the attribute's type" do
            api = Class.new(TestModel) do
              self.table_name = "typed_things"
              attribute :vip, :boolean
              attribute :untyped
            end
            expect(&declaring(api) { optional :vip, :boolean }).not_to raise_error
            expect(&declaring(api) { optional :vip, :integer }).not_to raise_error # same numeric group as a column
            expect(&declaring(api) { optional :vip, :string })
              .to raise_error(ArgumentError, /'vip' is declared :string but the attribute is :boolean/)
            expect(&declaring(api) { optional :untyped, :string }).not_to raise_error
            expect(&declaring(api) { optional :nope, :string }).to raise_error(ArgumentError, /'nope' does not exist/)
          end

          it "accepts a store_accessor, which lives in its store's column, without a type to compare" do
            expect(&declaring(stored) { optional :theme, :string }).not_to raise_error
            expect(&declaring(stored) { optional :theme, :integer }).not_to raise_error
          end

          it "names the missing store column, not a column for the accessor, when the store is gone" do
            expect(&declaring(stored) { optional :mode, :string }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'mode' is a store_accessor of :lost_store/)
              expect(e.message).to match(/no 'lost_store' column.*virtual: true/m)
              expect(e.message).not_to match(/generate migration AddModeTo/)
            end
          end

          it "names the target, and builds the migration for it, when an alias points at no column" do
            expect(&declaring(aliased) { optional :ghost_alias, :string }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'ghost_alias' is an alias of 'ghost', which does not exist in the database/)
              expect(e.message).to include("generate migration AddGhostToTypedThings ghost:string")
              expect(e.message).not_to match(/AddGhostAlias/)
            end
          end

          it "does not hang or raise on a cycle of aliases, and names where the walk ended" do
            cyclic = Class.new(TestModel) do
              self.table_name = "typed_things"
              self.attribute_aliases = { "a" => "b", "b" => "a" }
            end
            expect(&declaring(cyclic) { optional :a, :string }).to raise_error(ArgumentError, /'a' is an alias of 'b'/)
          end

          it "treats a duck-typed model whose attribute_aliases is nil as having none" do
            duck = Class.new do
              define_singleton_method(:table_name) { "ducks" }
              define_singleton_method(:table_exists?) { true }
              define_singleton_method(:column_names) { %w[count] }
              define_singleton_method(:columns_hash) { { "count" => Struct.new(:type).new(:integer) } }
              define_singleton_method(:attribute_aliases) { nil }
              define_singleton_method(:stored_attributes) { nil }
            end
            expect(&declaring(duck) { optional :count, :integer }).not_to raise_error
            expect(&declaring(duck) { optional :nope, :integer }).to raise_error(ArgumentError, /'nope' does not exist/)
          end

          it "finds an enum declared on the alias name itself, and names the field it was declared for" do
            on_alias = Class.new(TestModel) do
              self.table_name = "typed_things"
              alias_attribute :phase, :status
            end
            group = self.class
            group.spell_enum(on_alias, :phase, { pending: 0, shipped: 1 })
            stub_const("PhaseThing", on_alias)
            expect(&declaring(on_alias) { optional :phase, :string })
              .to raise_error(ArgumentError, /'phase' is an enum on PhaseThing.*in: PhaseThing\.phases\.keys/m)
            # The EnumType sits under the alias's target on Rails 7+; a plain enum still raises on assignment.
            expect(&declaring(on_alias) { optional :phase, :string }).to raise_error(ArgumentError, /then raise on assignment\./)
            expect(&declaring(on_alias) { optional :phase, :string, in: %w[pending shipped] }).not_to raise_error
          end

          it "says an enum on the target is reached through an alias" do
            stub_const("AliasedThing", aliased)
            expect(&declaring(aliased) { optional :state, :string }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'state' \(an alias of 'status'\) is an enum on AliasedThing/)
              expect(e.message).to include("in: AliasedThing.statuses.keys")
            end
          end

          describe "a store_accessor with prefix: or suffix:" do
            let(:prefixed) do
              Class.new(TestModel) do
                self.table_name = "typed_things"
                store_accessor :payload, :theme, prefix: true
                store_accessor :payload, :mode, suffix: :cfg
                store_accessor :payload, :tone, prefix: :ui
              end
            end

            it "accepts the name assignment takes, and refuses the bare key it does not" do
              expect(prefixed.new(payload_theme: "x").payload).to eq("theme" => "x")
              expect { prefixed.new(theme: "x") }.to raise_error(ActiveModel::UnknownAttributeError)
              %i[payload_theme mode_cfg ui_tone].each do |name|
                expect(&declaring(prefixed) { optional name, :string }).not_to raise_error
              end
              %i[theme mode tone].each do |name|
                expect(&declaring(prefixed) { optional name, :string })
                  .to raise_error(ArgumentError, /'#{name}' does not exist in the database/)
              end
            end
          end

          describe "a store_accessor reached through inheritance" do
            let(:parent) do
              Class.new(TestModel) do
                self.table_name = "typed_things"
                store_accessor :payload, :theme
                attr_accessor :scratch
              end
            end

            it "accepts an accessor a parent model declared, on a subclass that declares none" do
              child = Class.new(parent)
              expect(&declaring(child) { optional :theme, :string }).not_to raise_error
            end

            it "accepts the inherited accessor and the subclass's own side by side" do
              child = Class.new(parent) { store_accessor :payload, :mode }
              expect(&declaring(child) do
                optional :theme, :string
                optional :mode, :string
              end).not_to raise_error
            end

            it "accepts an inherited prefixed accessor under its assigned name only" do
              base = Class.new(TestModel) do
                self.table_name = "typed_things"
                store_accessor :payload, :tone, prefix: true
              end
              child = Class.new(base)
              expect(&declaring(child) { optional :payload_tone, :string }).not_to raise_error
              expect(&declaring(child) { optional :tone, :string }).to raise_error(ArgumentError, /'tone' does not exist/)
            end

            it "does not take an ordinary writer for a store accessor" do
              expect(&declaring(parent) { optional :scratch, :string }).to raise_error(ArgumentError, /'scratch' does not exist/)
            end

            it "still accepts a store accessor the model overrides, in the model, a subclass or a prepended module" do
              own = Class.new(parent) do
                def theme=(value)
                  super(value.to_s)
                end
              end
              child = Class.new(own) do
                def theme=(value)
                  super(value.to_s.strip)
                end
              end
              wrapper = Module.new do
                def theme=(value)
                  super(value.to_s)
                end
              end
              prepended = Class.new(parent) { prepend wrapper }
              [own, child, prepended].each do |model|
                expect(model.new(theme: 1).payload).to eq("theme" => "1")
                expect(&declaring(model) { optional :theme, :string }).not_to raise_error
              end
            end

            it "picks the store whose key is the longest match when stores share a key" do
              both = Class.new(TestModel) do
                self.table_name = "typed_things"
                store_accessor :payload, :name, prefix: :pay
                store_accessor :lost_store, :first_name, prefix: :lost
              end
              expect(&declaring(both) { optional :pay_name, :string }).not_to raise_error
              expect(&declaring(both) { optional :lost_first_name, :string })
                .to raise_error(ArgumentError, /'lost_first_name' is a store_accessor of :lost_store/)
            end
          end

          it "finds the store column behind an alias, and names the column the migration is for" do
            on_alias = Class.new(TestModel) do
              self.table_name = "typed_things"
              alias_attribute :prefs, :payload
              alias_attribute :lost, :lost_raw
              store_accessor :prefs, :color
              store_accessor :lost, :hue
            end
            expect(&declaring(on_alias) { optional :color, :string }).not_to raise_error
            expect(&declaring(on_alias) { optional :hue, :string }).to raise_error(ArgumentError) do |e|
              expect(e.message).to match(/'hue' is a store_accessor of :lost on .*no 'lost_raw' column/m)
            end
          end

          it "still reports a name that is neither a column, an alias nor a store key" do
            expect(&declaring(stored) { optional :nope, :string }).to raise_error(ArgumentError, /'nope' does not exist/)
          end
        end

        it "still skips virtual fields and a missing column still reports as missing" do
          expect(&declaring(typed) { optional :title, :integer, virtual: true }).not_to raise_error
          expect(&declaring(typed) { optional :nope, :integer }).to raise_error(ArgumentError, /does not exist/)
        end

        it "rejects an invalid setting at assignment" do
          expect { Permittable.check_column_types = "yes" }
            .to raise_error(ArgumentError, /check_column_types must be true or false/)
        end
      end
    end

    it "skips silently when the schema is unreachable (the ColumnGuard contract)" do
      unreachable = Class.new(TestModel) { self.table_name = "no_such_table" }
      expect do
        permittable_class { permit_params(:create, model: unreachable) { required :ghost, :string } }
      end.not_to raise_error
    end

    it "rejects a :model that is not a model class" do
      expect { permittable_class { permit_params(:create, model: "User") { required :name } } }
        .to raise_error(ArgumentError, /:model must be an ActiveRecord model class/)
    end

    it "model: true infers the class from controller_name, and raises without one" do
      stub_const("PermitUser", model)
      inferring = Class.new(FakeController) do
        def self.controller_name
          "permit_users"
        end
        include Permittable
      end
      expect { inferring.class_eval { permit_params(:create, model: true) { required :name, :string } } }
        .not_to raise_error
      expect(inferring.permit_rule_for(:create)[:model]).to eq(PermitUser)

      expect { permittable_class { permit_params(:create, model: true) { required :name } } }
        .to raise_error(ArgumentError, /model: true needs controller_name/)
    end
  end

  describe "transform:" do
    it "rejects a non-callable transform on scalar and array fields, and rejects it on nested fields" do
      expect { permittable_class { permit_params(:create) { required :a, :string, transform: :split } } }
        .to raise_error(ArgumentError, /:transform for field :a must be callable/)
      expect { permittable_class { permit_params(:create) { array :a, transform: :split } } }
        .to raise_error(ArgumentError, /:transform for field :a must be callable/)
      expect { permittable_class { permit_params(:create) { required(:a, transform: ->(v) { v }) { required :b } } } }
        .to raise_error(ArgumentError, /unknown option\(s\) :transform for field :a/)
    end

    it "reshapes a validated scalar (delimited string → array)" do
      result = permit({ ids: "1,2,3" }) do
        permit_params(:create) { required :ids, :string, transform: ->(v) { v.split(",") } }
      end
      expect(result[:ids]).to eq(%w[1 2 3])
    end

    it "runs AFTER validation — format sees the pre-transform string" do
      decl = proc do
        permit_params(:create) { required :ids, :string, format: /\A[\d,]+\z/, transform: ->(v) { v.split(",") } }
      end
      expect(permit({ ids: "1,2" }, &decl)[:ids]).to eq(%w[1 2])
      expect(violations_for({ ids: "1;2" }, &decl).details).to eq([{ param: "ids", code: "format" }])
    end

    it "does NOT run on defaults (stored as the contract reads them, untransformed) or absent fields" do
      decl = proc do
        permit_params(:create) { optional :ids, :string, default: "authored", transform: ->(v) { v.split(",") } }
      end
      expect(permit({}, &decl)[:ids]).to eq("authored")
      expect(permit({}) { permit_params(:create) { optional :ids, :string, transform: ->(_v) { raise "must not run" } } }
        .key?("ids")).to be(false)
    end

    it "reshapes a fully-valid array, but is skipped when any element violates" do
      decl = proc { permit_params(:create) { array :ids, of: :integer, transform: ->(a) { a.sum } } }
      expect(permit({ ids: %w[1 2 3] }, &decl)[:ids]).to eq(6)

      touchy = proc { permit_params(:create) { array :ids, of: :integer, transform: ->(a) { a.sum } } }
      e = violations_for({ ids: %w[1 x] }, &touchy)
      expect(e.details).to eq([{ param: "ids[1]", code: "invalid_type" }])
    end
  end

  describe "finalize" do
    it "requires a block, rejects a second declaration, and rejects nesting" do
      expect do
        permittable_class do
          permit_params(:create) do
            required :a
            finalize
          end
        end
      end
        .to raise_error(ArgumentError, /finalize requires a block/)
      expect do
        permittable_class do
          permit_params(:create) do
            required :a
            finalize { |p| p }
            finalize { |p| p }
          end
        end
      end
        .to raise_error(ArgumentError, /finalize may only be declared once/)
      expect do
        permittable_class do
          permit_params(:create) do
            required(:a) do
              required :b
              finalize { |p| p }
            end
          end
        end
      end
        .to raise_error(ArgumentError, /finalize is only available at the top level.*inside :a/)
    end

    it "restructures the validated hash — the zip-parallel-fields case" do
      signature = Struct.new(:image, :full_name, :debtor_id)
      decl = proc do
        permit_params(:create, root: :lease_addendum_form) do
          optional :resident_signatures, :string, transform: ->(v) { v.split("<<delimiter>>") }
          optional :signer_names,        :string, transform: ->(v) { v.split(",") }
          optional :signer_ids,          :string, transform: ->(v) { v.split(",") }

          finalize do |p|
            next p unless p[:resident_signatures]

            unless p[:signer_names]&.length == p[:resident_signatures].length &&
                   p[:signer_ids]&.length == p[:resident_signatures].length
              violate!("lease_addendum_form.signer_names", :length_mismatch)
            end

            p[:resident_signatures] = p[:resident_signatures]
                                      .zip(p[:signer_names], p[:signer_ids])
                                      .map { |image, name, id| signature.new(image, name, id) }
            p.except(:signer_names, :signer_ids)
          end
        end
      end

      result = permit({ lease_addendum_form: { resident_signatures: "img1<<delimiter>>img2",
                                               signer_names: "An,Binh", signer_ids: "7,9" } }, &decl)
      expect(result.keys).to eq(["resident_signatures"])
      expect(result[:resident_signatures].map(&:to_a)).to eq([%w[img1 An 7], %w[img2 Binh 9]])

      e = violations_for({ lease_addendum_form: { resident_signatures: "img1<<delimiter>>img2",
                                                  signer_names: "An", signer_ids: "7,9" } }, &decl)
      expect(e.details).to eq([{ param: "lease_addendum_form.signer_names", code: "length_mismatch" }])
    end

    it "violate! halts the block immediately — code after it never runs" do
      ran_past = false
      e = violations_for({ a: "x" }) do
        permit_params(:create) do
          required :a, :string
          finalize do |p|
            violate!("a", :nope)
            ran_past = true
            p
          end
        end
      end
      expect(e.details).to eq([{ param: "a", code: "nope" }])
      expect(ran_past).to be(false)
    end

    it "does not run when field validation already failed" do
      ran = false
      e = violations_for({}) do
        permit_params(:create) do
          required :a, :string
          finalize do |p|
            ran = true
            p
          end
        end
      end
      expect(e.details).to eq([{ param: "a", code: "missing" }])
      expect(ran).to be(false)
    end

    it "rewraps a plain Hash return with indifferent access, and rejects a non-Hash return" do
      result = permit({ a: "x" }) do
        permit_params(:create) do
          required :a, :string
          finalize { |p| { "combined" => p[:a] } }
        end
      end
      expect(result[:combined]).to eq("x")

      klass = permittable_class do
        permit_params(:create) do
          required :a, :string
          finalize { |p| p[:a] }
        end
      end
      expect { controller(klass, params: { a: "x" }).permitted_params }
        .to raise_error(ArgumentError, /finalize must return the params Hash \(got String\)/)
    end

    it "runs on a bare runner — controller state is out of reach (purity)" do
      klass = permittable_class do
        permit_params(:create) do
          required :a, :string
          finalize do |p|
            params
            p
          end
        end
      end
      expect { controller(klass, params: { a: "x" }).permitted_params }
        .to raise_error(NameError, /params/)
    end
  end

  describe "through the real ActionController stack", :integration do
    def build_api_controller(&extra)
      IntegrationHarness.build_controller do
        include Permittable

        permit_params :create, root: :user do
          required :name, :string, length: 1..80
          optional :age,  :integer, in: 18..120
          optional :plan, :string, default: "free"
        end

        def create
          render json: { received: permitted_params }
        end

        class_eval(&extra) if extra
      end
    end

    it "casts and defaults real form-encoded ActionController::Parameters" do
      result = IntegrationHarness.dispatch(build_api_controller, :create,
                                           method: "POST", params: { user: { name: "Jo", age: "30" } })
      expect(result.status).to eq(200)
      body = JSON.parse(result.body)
      expect(body["received"]).to eq("name" => "Jo", "age" => 30, "plan" => "free")
    end

    it "hands a :json field plain data, never nested ActionController::Parameters" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params(:create) { optional :metadata, :json }

        def create
          value = permitted_params[:metadata]
          # Assigning ActionController::Parameters to a jsonb attribute raises,
          # so what a contract passes through must already be plain data.
          leaked = value.values.map(&:class).map(&:name).grep(/Parameters/)
          render json: { classes: [value.class.name] + leaked }
        end
      end
      result = IntegrationHarness.dispatch(controller, :create, method: "POST",
                                                                params: { metadata: { nested: { deep: "1" } } })
      expect(result.status).to eq(200)
      expect(JSON.parse(result.body)["classes"]).to eq(["ActiveSupport::HashWithIndifferentAccess"])
    end

    it "instruments exactly once through the real rescue_from stack, however often the action reads" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params(:create, root: :user) do
          required :name, :string
          optional :note, :string
        end

        def create
          # The documented "would this request fail?" pattern, then the read.
          permittable_violations
          render json: { received: permitted_params }
        end
      end
      events = recording_notifications do
        @result = IntegrationHarness.dispatch(controller, :create, method: "POST",
                                                                   params: { user: { note: "hi" } })
      end
      expect(@result.status).to eq(422)
      expect(events.length).to eq(1)
      expect(events.first[:details]).to eq([{ param: "user.name", code: "missing" }])
    end

    it "rescues InvalidParameters into the 422 envelope with machine-readable details" do
      result = IntegrationHarness.dispatch(build_api_controller, :create,
                                           method: "POST", params: { user: { name: "Jo", age: "12" } })
      expect(result.status).to eq(422)
      body = JSON.parse(result.body)
      expect(body["success"]).to be(false)
      expect(body["error"]["code"]).to eq("invalid_parameters")
      expect(body["error"]["details"]).to eq([{ "param" => "user.age", "code" => "inclusion" }])
    end

    # A bare Metal controller has no callbacks and no rescue_from until the
    # app includes AbstractController::Callbacks and ActionController::Rescue,
    # and a developer adding modules one by one may put `include Permittable`
    # first. The gem's before_action and rescue_from used to be skipped
    # silently then (nothing registered them later), so `enforce: true` ran
    # the action on bad input and a lazy rule raised an unrescued
    # InvalidParameters. They are now registered at the first `permit_params`.
    describe "on a bare ActionController::Metal controller, whatever the include order" do
      # `order` lists the modules to include; :permittable marks where.
      # `rendering: :no_renderers` includes Rendering but not Renderers::All;
      # `:xml_only` adds Renderers with `use_renderers :xml` and no :json.
      def build_metal(order, rendering: true, &body)
        modules = { callbacks: AbstractController::Callbacks, rescue: ActionController::Rescue,
                    permittable: Permittable }
        Class.new(ActionController::Metal).tap do |klass|
          # One at a time, in Rails' own order: `include a, b` puts a in front.
          stack = [ActionController::Head, ActionController::StrongParameters]
          if rendering
            renderers = { no_renderers: [], xml_only: [ActionController::Renderers] }
                        .fetch(rendering, [ActionController::Renderers::All])
            stack = [AbstractController::Rendering, ActionController::Rendering, *renderers] + stack
          end
          stack.each { |mod| klass.include mod }
          klass.use_renderers :xml if rendering == :xml_only
          klass.define_singleton_method(:controller_path) { "metal_order" }
          order.each { |name| klass.include modules.fetch(name) }
          klass.class_eval(&body) if body
        end
      end

      # Rescue stays after Callbacks, as in ActionController::Base: a module
      # included later runs first, and a rescue_from only covers the
      # callbacks of a controller whose Rescue wraps them.
      [%i[permittable callbacks rescue], %i[callbacks permittable rescue],
       %i[callbacks rescue permittable]].each do |order|
        context "with the includes in the order #{order.join(', ')}" do
          it "rejects a bad request to an enforce: true rule before the action runs" do
            controller = build_metal(order) do
              permit_params(:create, enforce: true) { required :name, :string }
              def create = head(:accepted)
            end
            result = IntegrationHarness.dispatch(controller, :create, method: "POST", json: {})
            expect(result.status).to eq(422)
            expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "name", "code" => "missing" }])
          end

          it "reports a violation of a monitor-mode rule and runs the action" do
            controller = build_metal(order) do
              permit_params(:create, mode: :monitor) { required :name, :string }
              def create = head(:accepted)
            end
            events = recording_notifications do
              expect(IntegrationHarness.dispatch(controller, :create, method: "POST", json: {}).status).to eq(202)
            end
            expect(events.size).to eq(1)
          end

          it "rescues a lazy rule's InvalidParameters into the envelope" do
            controller = build_metal(order) do
              permit_params(:create) { required :name, :string }
              def create
                permitted_params
                head(:accepted)
              end
            end
            expect(IntegrationHarness.dispatch(controller, :create, method: "POST", json: {}).status).to eq(422)
          end

          it "registers the check once" do
            controller = build_metal(order) do
              permit_params(:create, enforce: true) { required :name, :string }
              permit_params(:update, enforce: true) { required :name, :string }
            end
            expect(controller._process_action_callbacks.map(&:filter).count(:enforce_params_contract)).to eq(1)
            expect(controller.rescue_handlers.count { |klass, _| klass == "Permittable::InvalidParameters" }).to eq(1)
          end
        end
      end

      # The README documents `skip_before_action :enforce_params_contract`;
      # healing must not bring back a callback the app took out.
      it "does not bring back a check the app skipped, when it was registered at the include" do
        controller = build_metal(%i[callbacks rescue permittable]) do
          skip_before_action :enforce_params_contract
          permit_params(:create, enforce: true) { required :name, :string }
          def create = head(:accepted)
        end
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", json: {}).status).to eq(202)
      end

      it "does not bring back a check the app skipped, when it was registered at a later permit_params" do
        controller = build_metal(%i[permittable callbacks rescue]) do
          permit_params(:create, enforce: true) { required :name, :string }
          skip_before_action :enforce_params_contract
          permit_params(:update, enforce: true) { required :name, :string }
          def create = head(:accepted)
        end
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", json: {}).status).to eq(202)
      end

      it "does not register the check again in a subclass of a controller that has it" do
        base = build_metal(%i[permittable callbacks rescue]) do
          permit_params(:create, enforce: true) { required :name, :string }
        end
        subclass = Class.new(base) do
          skip_before_action :enforce_params_contract
          permit_params(:update, enforce: true) { required :name, :string }
          def create = head(:accepted)
        end
        expect(IntegrationHarness.dispatch(subclass, :create, method: "POST", json: {}).status).to eq(202)
      end

      it "registers the check in a subclass that is the first to include the callbacks" do
        base = build_metal(%i[permittable]) { permit_params(:create) { required :name, :string } }
        subclass = Class.new(base) do
          include AbstractController::Callbacks
          include ActionController::Rescue

          permit_params(:update, enforce: true) { required :name, :string }
          def update = head(:accepted)
        end
        expect(IntegrationHarness.dispatch(subclass, :update, method: "PATCH", json: {}).status).to eq(422)
      end

      describe "when the controller cannot run the rule" do
        it "raises at class load for an enforce: true rule without AbstractController::Callbacks" do
          expect do
            build_metal(%i[permittable rescue]) { permit_params(:create, enforce: true) { required :name, :string } }
          end.to raise_error(ArgumentError, /include AbstractController::Callbacks/)
        end

        it "raises at class load for a monitor-mode rule without AbstractController::Callbacks" do
          expect do
            build_metal(%i[permittable rescue]) { permit_params(:create, mode: :monitor) { required :name, :string } }
          end.to raise_error(ArgumentError, /include AbstractController::Callbacks/)
        end

        # The rule's own mode wins, but a rule that declares none follows the
        # app-wide default, so it needs the callback just the same.
        context "with the app-wide Permittable.mode = :monitor" do
          around do |example|
            Permittable.mode = :monitor
            example.run
          ensure
            Permittable.mode = :enforce
          end

          # Permittable.mode is usually set by an initializer, so the class-load
          # check reads only the rule's own mode: an app must still boot. The
          # audit reports the action as not covered (see Audit.inert_reason).
          it "still loads a rule with no mode of its own, without AbstractController::Callbacks" do
            expect do
              build_metal(%i[permittable rescue]) { permit_params(:create) { required :name, :string } }
            end.not_to raise_error
          end

          # The effective mode may only add a requirement, never remove one.
          it "still raises for an enforce: true rule with no mode: when Rescue is missing" do
            expect do
              build_metal(%i[callbacks permittable]) { permit_params(:create, enforce: true) { required :name, :string } }
            end.to raise_error(ArgumentError, /include ActionController::Rescue/)
          end

          it "still raises for a rule's own mode: :monitor without AbstractController::Callbacks" do
            expect do
              build_metal(%i[permittable rescue]) { permit_params(:create, mode: :monitor) { required :name, :string } }
            end.to raise_error(ArgumentError, /include AbstractController::Callbacks/)
          end

          it "does not raise for a rule that declares mode: :enforce, which runs from the action" do
            expect do
              build_metal(%i[permittable rescue]) { permit_params(:create, mode: :enforce) { required :name, :string } }
            end.not_to raise_error
          end

          it "does not raise once the controller has the callbacks" do
            expect do
              build_metal(%i[callbacks rescue permittable]) { permit_params(:create) { required :name, :string } }
            end.not_to raise_error
          end
        end

        it "raises at class load for an enforce: true rule without ActionController::Rescue" do
          expect do
            build_metal(%i[callbacks permittable]) { permit_params(:create, enforce: true) { required :name, :string } }
          end.to raise_error(ArgumentError, /include ActionController::Rescue/)
        end

        # A module included later is in front: Rescue included first wraps only
        # the action, so the before_action's InvalidParameters escapes as a 500.
        [%i[rescue callbacks permittable], %i[permittable rescue callbacks], %i[rescue permittable callbacks]].each do |order|
          it "raises at class load for an enforce: true rule when Rescue is included before Callbacks (#{order.join(', ')})" do
            expect do
              build_metal(order) { permit_params(:create, enforce: true) { required :name, :string } }
            end.to raise_error(ArgumentError, /include ActionController::Rescue after AbstractController::Callbacks/)
          end
        end

        it "lets Rescue come before Callbacks for a rule that never raises from a callback" do
          expect do
            build_metal(%i[rescue callbacks permittable]) do
              permit_params(:create, enforce: true, mode: :monitor) { required :name, :string }
              permit_params(:update) { required :name, :string }
            end
          end.not_to raise_error
        end

        # A Metal controller without ActionController::Rendering has no
        # `render`: the gem writes the response through Metal's own
        # status=, content_type= and response_body= instead, and the bytes
        # are those `render json:` would have sent.
        describe "without the rendering modules" do
          let(:order) { %i[callbacks rescue permittable] }

          def dispatch_create(controller, json: {})
            result = IntegrationHarness.dispatch(controller, :create, method: "POST", json: json)
            [result.status, result.header("Content-Type"), result.body]
          end

          after { Permittable.error_format = :envelope }

          { "enforce: true" => { enforce: true }, "lazy" => {} }.each do |label, options|
            it "answers a #{label} rule's 422 with the envelope the rendering controller sends" do
              build = lambda do |rendering|
                build_metal(order, rendering: rendering) do
                  permit_params(:create, **options) { required :name, :string }
                  def create
                    permitted_params
                    head(:accepted)
                  end
                end
              end
              status, type, body = dispatch_create(build.call(false))
              expect(dispatch_create(build.call(true))).to eq([status, type, body])
              expect(status).to eq(422)
              expect(type).to start_with("application/json")
              expect(JSON.parse(body)).to include("success" => false)
              expect(JSON.parse(body)["error"]).to include("code" => "invalid_parameters",
                                                           "details" => [{ "param" => "name", "code" => "missing" }])
            end
          end

          it "answers a missing root with 400" do
            controller = build_metal(order, rendering: false) do
              permit_params(:create, enforce: true, root: :user) { required :name, :string }
              def create = head(:accepted)
            end
            status, type, body = dispatch_create(controller)
            expect(status).to eq(400)
            expect(type).to start_with("application/json")
            expect(JSON.parse(body)["error"]["code"]).to eq("invalid_parameters")
          end

          it "answers under error_format :problem with the problem document the rendering controller sends" do
            Permittable.error_format = :problem
            build = lambda do |rendering|
              build_metal(order, rendering: rendering) do
                permit_params(:create, enforce: true) { required :name, :string }
                def create = head(:accepted)
              end
            end
            status, type, body = dispatch_create(build.call(false))
            expect(dispatch_create(build.call(true))).to eq([status, type, body])
            expect(status).to eq(422)
            expect(type).to start_with("application/problem+json")
            expect(JSON.parse(body)).to include("title" => "Invalid parameters", "status" => 422)
          end

          # ActionController::Rendering defines `render`, but without
          # Renderers::All it has no :json renderer: `render json:` answered
          # 200 text/plain " " and the rejected request looked like a success.
          { envelope: "application/json", problem: "application/problem+json" }.each do |format, media|
            %i[no_renderers xml_only].each do |rendering|
              it "answers 422 under error_format :#{format} with Rendering and #{rendering} but no :json" do
                Permittable.error_format = format
                controller = build_metal(order, rendering: rendering) do
                  permit_params(:create, root: :user, enforce: true) { required :name, :string }
                  def create = head(:accepted)
                end
                status, type, body = dispatch_create(controller, json: { user: { nme: "x" } })
                expect(status).to eq(422)
                expect(type).to start_with(media)
                expect(JSON.parse(body)).to include(format == :problem ? { "status" => 422 } : { "success" => false })
              end
            end
          end

          # A `render` the host wrote answers for itself, whatever renderers
          # the controller has: the gem must not bypass it.
          it "keeps calling a host-written render when there is no :json renderer" do
            controller = build_metal(order, rendering: :no_renderers) do
              permit_params(:create, root: :user, enforce: true) { required :name, :string }
              def create = head(:accepted)

              def render(json:, status:, content_type: nil)
                headers["X-Host-Render"] = "1"
                self.status = status
                self.content_type = content_type
                self.response_body = [json.to_json]
              end
            end
            result = IntegrationHarness.dispatch(controller, :create, method: "POST", json: { user: { nme: "x" } })
            expect(result.status).to eq(422)
            expect(result.header("X-Host-Render")).to eq("1")
            expect(JSON.parse(result.body)).to include("success" => false)
          end

          it "delegates to a private render_error defined below permit_params" do
            controller = build_metal(order, rendering: false) do
              permit_params(:create, enforce: true) { required :name, :string }
              def create = head(:accepted)

              private

              def render_error(code:, **)
                self.status = 418
                self.response_body = "custom #{code}"
              end
            end
            expect(dispatch_create(controller)).to include(418, "custom invalid_parameters")
          end

          it "still lets a monitor-mode rule run the action" do
            controller = build_metal(order, rendering: false) do
              permit_params(:create, mode: :monitor) { required :name, :string }
              def create = head(:accepted)
            end
            expect(IntegrationHarness.dispatch(controller, :create, method: "POST", json: {}).status).to eq(202)
          end
        end

        it "lets a lazy rule, which the action can rescue itself, and a monitor rule without Rescue load" do
          expect do
            build_metal(%i[permittable]) { permit_params(:create) { required :name, :string } }
            build_metal(%i[callbacks permittable]) { permit_params(:create, mode: :monitor) { required :name, :string } }
          end.not_to raise_error
        end

        it "leaves a host that is not a controller as it was" do
          expect do
            Class.new do
              include Permittable

              permit_params(:create, enforce: true) { required :name, :string }
            end
          end.not_to raise_error
        end
      end
    end

    describe "the envelope's content type" do
      # respond_to sets the response's content type to the negotiated format
      # BEFORE the block runs, and Rails' `render json:` only sets
      # application/json when none is set yet. So with html listed first, the
      # JSON envelope used to go out as text/html.
      def build_negotiating_controller
        IntegrationHarness.build_controller do
          include Permittable

          permit_params :create, root: :user do
            required :name, :string
          end

          def create
            respond_to do |format|
              format.html { render json: { received: permitted_params } }
              format.json { render json: { received: permitted_params } }
            end
          end
        end
      end

      let(:browser_accept) { "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" }

      it "is application/json for a browser form post to an action that negotiates with respond_to" do
        result = IntegrationHarness.dispatch(build_negotiating_controller, :create, method: "POST",
                                                                                    params: { user: { nme: "x" } },
                                                                                    accept: browser_accept)
        expect(result.status).to eq(422)
        expect(result.header("Content-Type")).to start_with("application/json")
        expect(JSON.parse(result.body)["success"]).to be(false)
      end

      it "is application/json for a JSON body sent with curl's Accept: */*" do
        result = IntegrationHarness.dispatch(build_negotiating_controller, :create, method: "POST",
                                                                                    json: { user: { nme: "x" } },
                                                                                    accept: "*/*")
        expect(result.status).to eq(422)
        expect(result.header("Content-Type")).to start_with("application/json")
        expect(JSON.parse(result.body)["error"]["code"]).to eq("invalid_parameters")
      end

      it "is application/json when the client asks for JSON" do
        result = IntegrationHarness.dispatch(build_negotiating_controller, :create, method: "POST",
                                                                                    json: { user: { nme: "x" } },
                                                                                    accept: "application/json")
        expect(result.status).to eq(422)
        expect(result.header("Content-Type")).to start_with("application/json")
      end

      # A host that registers a vendor JSON type and negotiates it with
      # respond_to already has a JSON media type on the response; the envelope
      # must keep it rather than flatten it to application/json.
      context "when the response already carries a vendor JSON media type" do
        before { Mime::Type.register("application/vnd.api+json", :jsonapi) }
        after { Mime::Type.unregister(:jsonapi) }

        def build_jsonapi_controller
          IntegrationHarness.build_controller do
            include Permittable

            permit_params :create, root: :user do
              required :name, :string
            end

            def create
              respond_to do |format|
                format.html { render json: { received: permitted_params } }
                format.jsonapi { render json: { received: permitted_params } }
              end
            end
          end
        end

        it "keeps application/vnd.api+json on the envelope" do
          result = IntegrationHarness.dispatch(build_jsonapi_controller, :create, method: "POST",
                                                                                  json: { user: { nme: "x" } },
                                                                                  accept: "application/vnd.api+json")
          expect(result.status).to eq(422)
          expect(result.header("Content-Type")).to start_with("application/vnd.api+json")
          expect(JSON.parse(result.body)["error"]["code"]).to eq("invalid_parameters")
        end
      end

      it "stays application/json for a controller that does not negotiate" do
        result = IntegrationHarness.dispatch(build_api_controller, :create, method: "POST",
                                                                            params: { user: { age: "12" } },
                                                                            accept: browser_accept)
        expect(result.status).to eq(422)
        expect(result.header("Content-Type")).to start_with("application/json")
      end
    end

    it "renders 400 when the root key is missing" do
      result = IntegrationHarness.dispatch(build_api_controller, :create,
                                           method: "POST", params: { name: "rootless" })
      expect(result.status).to eq(400)
      expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "user", "code" => "missing" }])
    end

    it "enforce: true rejects before the action body runs" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params :create, root: :user, enforce: true do
          required :name, :string
        end

        def create
          raise "action body must not run"
        end
      end
      result = IntegrationHarness.dispatch(controller, :create, method: "POST", params: {})
      expect(result.status).to eq(400)
    end

    it "mode: :monitor lets a violating request through to the action with the raw payload" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params :create, root: :user, mode: :monitor do
          required :name, :string
          optional :age,  :integer, in: 18..120
        end

        def create
          render json: { received: permitted_params, violations: permittable_violations }
        end
      end
      result = IntegrationHarness.dispatch(controller, :create,
                                           method: "POST", params: { user: { name: "Jo", age: "12" } })
      expect(result.status).to eq(200)
      body = JSON.parse(result.body)
      expect(body["received"]).to eq("name" => "Jo", "age" => "12")
      expect(body["violations"]).to eq([{ "param" => "user.age", "code" => "inclusion" }])
    end

    it "unknown: :error does not flag Rails' routing keys on top-level contracts" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params :index, unknown: :error do
          optional :page, :integer, default: 1
        end

        def index
          render json: permitted_params
        end
      end
      result = IntegrationHarness.dispatch(controller, :index, query: "page=2")
      expect(result.status).to eq(200)
      expect(JSON.parse(result.body)).to eq("page" => 2)

      result = IntegrationHarness.dispatch(controller, :index, query: "page=2&rogue=1")
      expect(result.status).to eq(422)
      expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "rogue", "code" => "unknown" }])
    end

    it "unknown: :error does not flag a CSRF param renamed via request_forgery_protection_token" do
      controller = IntegrationHarness.build_controller do
        self.request_forgery_protection_token = :csrf_token

        include Permittable

        permit_params :create, unknown: :error do
          required :name, :string
        end

        def create
          render json: permitted_params
        end
      end
      result = IntegrationHarness.dispatch(controller, :create,
                                           method: "POST", params: { name: "Jo", csrf_token: "tok" })
      expect(result.status).to eq(200)
      expect(JSON.parse(result.body)).to eq("name" => "Jo")
    end

    describe "a form built with Rails' date_select, datetime_select and time_select" do
      let(:view) { ActionView::Base.empty }
      let(:events_controller) do
        IntegrationHarness.build_controller do
          include Permittable

          permit_params :create, root: :event, unknown: :error do
            required :title,     :string
            required :starts_on, :date
            optional :opens_at,  :datetime
            optional :ends_on,   :date, nullable: true
          end

          def create
            render json: permitted_params.to_h.transform_values { |value| [value.class.name, value.to_s] }
          end
        end
      end

      # Posts what a browser submits for these form controls: each select's
      # chosen option (the first, its prompt, when none is selected) and each
      # hidden input, form-encoded under the names the helpers gave them. A
      # hidden input rendered without a value attribute (the part a helper
      # discards without a default) is submitted as an empty string.
      def submit(*controls)
        fields = controls.join.scan(%r{<select[^>]*name="([^"]+)"[^>]*>(.*?)</select>|<input([^>]*)>}m)
        pairs = fields.map do |select, options, input|
          next [input[/name="([^"]+)"/, 1], input[/value="([^"]*)"/, 1].to_s] if input

          option = options[/<option[^>]*selected[^>]*>/] || options[/<option[^>]*>/]
          [select, option[/value="([^"]*)"/, 1]]
        end
        body = URI.encode_www_form([["event[title]", "Ruby Night"], *pairs])
        IntegrationHarness.dispatch(events_controller, :create, method: "POST", params: body)
      end

      it "reads each helper's parts as the field it names" do
        result = submit(view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)),
                        view.datetime_select(:event, :opens_at, default: Time.utc(2026, 10, 17, 9, 30)))
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("title" => ["String", "Ruby Night"], "starts_on" => %w[Date 2026-10-17],
                                              "opens_at" => ["Time", "2026-10-17 09:30:00 UTC"])

        result = submit(view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)),
                        view.time_select(:event, :opens_at, default: Time.utc(2026, 10, 17, 9, 30)))
        expect(JSON.parse(result.body)["opens_at"]).to eq(["Time", "2026-10-17 09:30:00 UTC"])
      end

      it "reads a date_select left on its prompts as the field sent empty" do
        result = submit(view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)),
                        view.date_select(:event, :ends_on, prompt: true))
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["ends_on"]).to eq(["NilClass", ""])

        result = submit(view.date_select(:event, :starts_on, prompt: true))
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "event.starts_on", "code" => "missing" }])
      end

      # Rails fills a part it discards through a HIDDEN input even while the
      # visible selects sit on their prompts, so these forms reach the
      # contract with some parts filled and the rest blank: what
      # ActiveRecord reads as nil (ActiveModel::Type::Date.new.cast with
      # {1 => nil, 2 => nil, 3 => 1}).
      it "reads a month/year picker left on its prompts as the field sent empty, though discard_day sends (3i)=1" do
        controls = [view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)),
                    view.date_select(:event, :ends_on, discard_day: true, prompt: true)]
        expect(controls.last).to include('name="event[ends_on(3i)]" value="1"')
        result = submit(*controls)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["ends_on"]).to eq(["NilClass", ""])

        # Picked, the same picker reads as the first of the month.
        picked = view.date_select(:event, :ends_on, discard_day: true, default: Date.new(2026, 11, 20))
        expect(JSON.parse(submit(controls.first, picked).body)["ends_on"]).to eq(%w[Date 2026-11-01])
      end

      it "reads a datetime_select with discard_minute left on its prompts as sent empty, the (5i) it submits being blank" do
        controls = [view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)),
                    view.datetime_select(:event, :opens_at, discard_minute: true, prompt: true)]
        expect(controls.last).to match(/<input[^>]*name="event\[opens_at\(5i\)\]"(?![^>]*value=)/)
        result = submit(*controls)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body).keys).to eq(%w[title starts_on])

        # With a value the hidden input carries the minute it had, so nothing is blank.
        picked = view.datetime_select(:event, :opens_at, discard_minute: true, default: Time.utc(2026, 10, 17, 9, 30))
        expect(JSON.parse(submit(controls.first, picked).body)["opens_at"]).to eq(["Time", "2026-10-17 09:30:00 UTC"])
      end

      it "reads a date_select on a :datetime field as midnight, as ActiveRecord does, the time parts it never sends being 00" do
        control = view.date_select(:event, :opens_at, default: Date.new(2026, 10, 17))
        expect(control).not_to include("opens_at(4i)")
        result = submit(view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)), control)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["opens_at"]).to eq(["Time", "2026-10-17 00:00:00 UTC"])
      end

      it "reads a datetime_select with discard_hour as midnight of the day picked, the hour and minute it never sends being 00" do
        control = view.datetime_select(:event, :opens_at, discard_hour: true, default: Time.utc(2026, 10, 17, 9, 30))
        expect(control).not_to include("opens_at(4i)")
        result = submit(view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)), control)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["opens_at"]).to eq(["Time", "2026-10-17 00:00:00 UTC"])
      end

      it "still refuses a time_select with ignore_date, which sends no date for the :datetime to be on" do
        control = view.time_select(:event, :opens_at, ignore_date: true, default: Time.utc(2026, 10, 17, 9, 30))
        expect(control).not_to include("opens_at(1i)")
        result = submit(view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)), control)
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "event.opens_at", "code" => "invalid_type" }])
      end

      it "reads a time_select left on its prompts as ActiveRecord does: the date its hidden inputs send, at 00:00" do
        controls = [view.date_select(:event, :starts_on, default: Date.new(2026, 10, 17)),
                    view.time_select(:event, :opens_at, prompt: true)]
        expect(controls.last).to include('name="event[opens_at(1i)]" value="1"')
        result = submit(*controls)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["opens_at"]).to eq(["Time", "0001-01-01 00:00:00 UTC"])
      end
    end

    describe "date_select parts sent beside the field's own key, with a real request" do
      # The documented adoption path: `enforce: true` for the contract, and a
      # legacy action that still hands the model `permit(:starts_on)`, which
      # lets the parts through too. ActiveRecord assigns multiparameter
      # attributes after ordinary ones, so parts nobody validated would win.
      def build_events_controller(**rule)
        IntegrationHarness.build_controller do
          include Permittable

          permit_params :create, root: :event, enforce: true, **rule do
            required :starts_on, :date, validate: ->(d) { d >= Date.new(2026, 1, 1) || "must be 2026 or later" }
          end

          def create
            render json: { contract: permitted_params, legacy: params.require(:event).permit(:starts_on).to_h }
          end
        end
      end

      let(:both) do
        { "event[starts_on]" => "2026-06-01", "event[starts_on(1i)]" => "1999",
          "event[starts_on(2i)]" => "1", "event[starts_on(3i)]" => "1" }
      end

      it "is a 422 naming the parts under unknown: :error, not a stored 1999-01-01 no rule saw" do
        result = IntegrationHarness.dispatch(build_events_controller(unknown: :error), :create,
                                             method: "POST", params: both)
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq(
          %w[1i 2i 3i].map { |part| { "param" => "event.starts_on(#{part})", "code" => "unknown" } }
        )
      end

      it "reads the field's own key under the default unknown: :ignore, the parts not in permitted_params" do
        result = IntegrationHarness.dispatch(build_events_controller, :create, method: "POST", params: both)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["contract"]).to eq("starts_on" => "2026-06-01")
      end

      it "still reads the parts as the field when the key is not sent" do
        parts_only = both.except("event[starts_on]")
        result = IntegrationHarness.dispatch(build_events_controller(unknown: :error), :create,
                                             method: "POST", params: parts_only)
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)["contract"]).to eq("starts_on" => "1999-01-01")
      end
    end

    describe "unknown: :error on a rootless contract, with a real request" do
      # `wrap:` names the wrapper key: a String, as Rails derives it from
      # controller_name, or a Symbol, as the Rails docs write
      # `wrap_parameters :user`. `rule` overrides the permit_params options.
      def build_rootless_controller(wrap: nil, **rule, &fields)
        IntegrationHarness.build_controller do
          include Permittable

          wrap_parameters wrap, format: [:json] if wrap
          permit_params(:create, :update, unknown: :error, **rule, &fields)

          def create
            render json: permitted_params
          end

          def update
            render json: permitted_params
          end
        end
      end

      it "does not flag the router's path parameters (PATCH /users/1 merges `id`)" do
        controller = build_rootless_controller { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", params: { name: "Jo" },
                                                                  path_params: { id: "1" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo")
      end

      # Rails parks a JSON body that is not an object (`[1]`, `5`, `"x"`) under
      # `_json`, a key no client wrote, so reporting it as an "unknown"
      # parameter told the client nothing it could act on. It is the same
      # malformed envelope as a rooted contract's non-object body: a 400.
      it "reports a JSON body that is not an object as a malformed body, never as an unknown `_json`" do
        controller = build_rootless_controller { optional :name, :string }
        ["[1,2]", "5", '"x"'].each do |body|
          result = IntegrationHarness.dispatch(controller, :create, method: "POST", raw_json: body)
          expect(result.status).to eq(400), "for #{body}: #{result.body}"
          expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "(body)", "code" => "invalid_type" }])
        end
        # A JSON null body is no object either.
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", raw_json: "null").status).to eq(400)
        # A real object that also carries other keys is an object: `_json` is
        # then just a key it sent, unknown like any other.
        mixed = IntegrationHarness.dispatch(controller, :create, method: "POST", raw_json: '{"_json":[1],"name":"ok"}')
        expect([mixed.status, JSON.parse(mixed.body)["error"]["details"]])
          .to eq([422, [{ "param" => "_json", "code" => "unknown" }]])
        # A declared `_json`, a form field of that name, and ordinary bodies are untouched.
        declared = build_rootless_controller { optional :_json, :json }
        expect(IntegrationHarness.dispatch(declared, :create, method: "POST", raw_json: '{"_json":{"a":1}}').status).to eq(200)
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", raw_json: '{"name":"x"}').status).to eq(200)
        form = IntegrationHarness.dispatch(controller, :create, method: "POST", params: "_json=1")
        expect(JSON.parse(form.body)["error"]["details"]).to eq([{ "param" => "_json", "code" => "unknown" }])
      end

      # image_submit_tag renders <input type="image"> with no name, which a
      # browser submits as the click point `x=12&y=7`; named, as `save.x`.
      it "does not flag the click point of an image_submit_tag, which f.submit and f.button never send" do
        controller = build_rootless_controller { optional :name, :string }
        view = ActionView::Base.empty
        expect(view.image_submit_tag("save.png")).not_to include("name=")
        expect(view.image_submit_tag("save.png", name: "save")).to include('name="save"')

        ["name=Jo&authenticity_token=t&x=12&y=7", "name=Jo&save.x=12&save.y=7",
         "name=Jo&commit=Save", "name=Jo&button="].each do |body|
          result = IntegrationHarness.dispatch(controller, :create, method: "POST", params: body)
          expect(result.status).to eq(200), "for #{body}: #{result.body}"
          expect(JSON.parse(result.body)).to eq("name" => "Jo")
        end

        result = IntegrationHarness.dispatch(controller, :create, method: "POST", params: "name=Jo&x=12")
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "x", "code" => "unknown" }])
      end

      it "does not flag ParamsWrapper's copy of a JSON body under the wrapper key" do
        controller = build_rootless_controller(wrap: "user") { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo" },
                                                                  path_params: { id: "1" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo")
      end

      it "still flags a genuine extra key alongside the path and wrapper keys" do
        controller = build_rootless_controller(wrap: "user") { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo", rogue: 1 },
                                                                  path_params: { id: "1" })
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "rogue", "code" => "unknown" }])
      end

      it "still flags a client-sent key that merely shares the wrapper's name" do
        # ParamsWrapper leaves a body alone when it already carries the key,
        # so here `user` is the client's own and is exempt from nothing.
        controller = build_rootless_controller(wrap: "user") { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH",
                                                                  json: { name: "Jo", user: { admin: true } })
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "user", "code" => "unknown" }])
      end

      it "still flags a client-sent key that shares a Symbol wrapper name" do
        # `wrap_parameters :user` makes ParamsWrapper ask the string-keyed
        # params for :user, so it answers "not sent" and wraps anyway. Whether
        # the client sent the key must not hang on that spelling.
        controller = build_rootless_controller(wrap: :user) { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH",
                                                                  json: { name: "Jo", user: { admin: true } })
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "user", "code" => "unknown" }])
      end

      it "does not flag the copy under a Symbol wrapper name either" do
        controller = build_rootless_controller(wrap: :user) { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo")
      end

      # A scalar field that shares the wrapper key's name is ABSENT when Rails
      # made the copy: the client never sent it. Validating the copy instead
      # rejected a well-formed body as that field's invalid_type.
      it "treats a declared scalar field named like the wrapper key as absent when Rails made the copy" do
        controller = build_rootless_controller(wrap: "feedback") do
          optional :rating, :integer
          optional :feedback, :string
        end
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { rating: 5 })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("rating" => 5)
      end

      # A rootless contract that declares the wrapper key as a hash container
      # is reading Rails' copy ON PURPOSE — a root: spelled as a field — and
      # did so before the copy was ever dropped. It keeps the copy.
      it "keeps the copy for a rootless contract that reads it through a nested field" do
        controller = build_rootless_controller(wrap: "user", unknown: :ignore) do
          required :user do
            required :name, :string
          end
        end
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("user" => { "name" => "Jo" })
      end

      it "keeps the copy for a rootless contract that reads it as :json" do
        controller = build_rootless_controller(wrap: "user") do
          optional :name, :string
          optional :user, :json
        end
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo", "user" => { "name" => "Jo" })
      end

      it "still validates that declared field when the client sent the key itself" do
        # The body already carries `user`, so ParamsWrapper stays out of it
        # and the value is the client's own.
        controller = build_rootless_controller(wrap: "user") do
          optional :name, :string
          optional :user, :string
        end
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo", user: "x" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo", "user" => "x")

        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo", user: { a: 1 } })
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "user", "code" => "invalid_type" }])
      end

      it "resets the recorded wrapper key on every dispatch of a reused controller" do
        # Rails builds a controller per request, so this pins down only the
        # one piece of state this concern records before ParamsWrapper runs:
        # a request ParamsWrapper does not wrap (a form POST) must leave no
        # key behind from the one before. It does not claim a reused instance
        # is otherwise fresh — Metal#dispatch keeps @_params, for one.
        controller = build_rootless_controller(wrap: "user") { optional :name, :string }
        instance = controller.new
        IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo" }, instance: instance)
        expect(instance.instance_variable_get(:@permittable_wrapper_key)).to eq("user")

        IntegrationHarness.dispatch(controller, :create, method: "POST", params: { name: "Jo" }, instance: instance)
        expect(instance.instance_variable_get(:@permittable_wrapper_key)).to be_nil
      end

      it "still validates a declared path parameter" do
        controller = build_rootless_controller { required :id, :integer }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", path_params: { id: "abc" })
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "id", "code" => "invalid_type" }])
      end

      it "leaves the path parameters and the wrapper's copy out of monitor mode's pass-through" do
        # permitted_params carries only declared keys; a legacy action being
        # monitored still reads params[:id] and params[:user] from params.
        controller = build_rootless_controller(wrap: "user", mode: :monitor) { optional :name, :string }
        result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "Jo", rogue: 1 },
                                                                  path_params: { id: "1" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo")
      end

      # Rails' own stack puts ParamsWrapper in ActionController::Base, behind
      # an ApplicationController's Permittable. A Metal controller that
      # includes it in a subclass puts it IN FRONT, so its process_action
      # wraps first — and a probe hooked on process_action then saw only the
      # wrapped params, and every wrapped JSON request was a 422 again.
      it "does not flag the copy when ParamsWrapper comes before Permittable in the ancestor chain" do
        base = Class.new(ActionController::Metal) do
          include Permittable

          permit_params :create, unknown: :error do
            required :name, :string
          end

          def create
            self.content_type = "application/json"
            self.response_body = JSON.generate(permitted_params)
          rescue Permittable::InvalidParameters => e
            self.status = 422
            self.response_body = JSON.generate(e.details)
          end
        end
        controller = Class.new(base) do
          include ActionController::ParamsWrapper

          wrap_parameters :user, format: [:json]
        end
        expect(controller.ancestors.index(ActionController::ParamsWrapper))
          .to be < controller.ancestors.index(Permittable)

        result = IntegrationHarness.dispatch(controller, :create, method: "POST", json: { name: "Jo" })
        expect(result.status).to eq(200)
        expect(JSON.parse(result.body)).to eq("name" => "Jo")

        # A client's own `user` is still the client's in this order too.
        result = IntegrationHarness.dispatch(controller, :create, method: "POST",
                                                                  json: { name: "Jo", user: { admin: true } })
        expect(result.status).to eq(422)
        expect(JSON.parse(result.body)).to eq([{ "param" => "user", "code" => "unknown" }])
      end

      it "never turns the hook that records the wrapper key into an action" do
        metal = Class.new(ActionController::Metal) { include Permittable }
        expect(build_rootless_controller(wrap: "user") { optional :name, :string }.action_methods)
          .not_to include("process")
        expect(metal.action_methods).not_to include("process")
      end

      describe "the concern's public methods" do
        let(:gem_methods) { Permittable.public_instance_methods(false).map(&:to_s) }
        let(:api) { Class.new(ActionController::API) { include Permittable } }

        it "are never actions, on Base, API and Metal controllers and their subclasses" do
          metal = Class.new(ActionController::Metal) { include Permittable }
          base = build_rootless_controller { optional :name, :string }
          expect(gem_methods).to include("permitted_params", "enforce_params_contract")

          [base, Class.new(base), api, Class.new(api), metal, Class.new(metal)].each do |klass|
            expect(klass.action_methods.map(&:to_s) & gem_methods).to eq([])
          end
        end

        it "are not dispatched by a route naming them" do
          controller = build_rootless_controller { optional :name, :string }

          %i[enforce_params_contract permitted_params permittable_violations render_invalid_parameters].each do |action|
            expect { IntegrationHarness.dispatch(controller, action, method: "POST", params: { name: "x" }) }
              .to raise_error(AbstractController::ActionNotFound)
          end
        end

        it "keep the host's own actions, and the memo clears when one is added" do
          controller = build_rootless_controller { optional :name, :string }
          expect(controller.action_methods).to include("create", "update")

          controller.define_method(:later) { head :ok }
          expect(controller.action_methods).to include("later")
          expect(controller.action_methods.map(&:to_s) & gem_methods).to eq([])
        end

        it "can still be skipped and called by the host" do
          controller = build_rootless_controller { optional :name, :string }
          skipping = Class.new(controller) { skip_before_action :enforce_params_contract }

          expect(controller.public_method_defined?(:permitted_params)).to be(true)
          result = IntegrationHarness.dispatch(skipping, :create, method: "POST", params: { name: "x" })
          expect(result.status).to eq(200)
        end
      end

      # The probe is a content-type lookup and a params read, and only a
      # contract that reads its input without the copy, or is rooted at the
      # wrapper key (a non-object body must not pass as its root), acts on
      # its answer. ParamsWrapper asks `_wrapper_enabled?` once itself, on
      # every request, so any second ask is the probe's.
      describe "probing the request for the wrapper's copy" do
        def dispatch_counting_probes(controller, action, **request)
          instance = controller.new
          asked = 0
          allow(instance).to receive(:_wrapper_enabled?).and_wrap_original do |original|
            asked += 1
            original.call
          end
          result = IntegrationHarness.dispatch(controller, action, instance: instance, **request)
          [result, asked]
        end

        it "is skipped on a controller none of whose contracts would act on the answer" do
          controller = IntegrationHarness.build_controller do
            include Permittable

            wrap_parameters :user, format: [:json]
            permit_params(:create, root: :account, unknown: :error) { required :name, :string }
            permit_params(:update, unknown: :ignore) { optional :name, :string }

            def create
              render json: permitted_params
            end

            def update
              render json: permitted_params
            end
          end
          result, asked = dispatch_counting_probes(controller, :create, method: "POST", json: { account: { name: "Jo" } })
          expect(result.status).to eq(200)
          expect(asked).to eq(1)

          result, asked = dispatch_counting_probes(controller, :update, method: "PATCH", json: { name: "Jo" })
          expect(result.status).to eq(200)
          expect(JSON.parse(result.body)).to eq("name" => "Jo")
          expect(asked).to eq(1)
        end

        it "runs for a root: contract at the wrapper key, where a non-object body must not pass as the root" do
          controller = IntegrationHarness.build_controller do
            include Permittable

            wrap_parameters :user, format: [:json]
            permit_params(:create, root: :user, unknown: :error) { required :name, :string }

            def create
              render json: permitted_params
            end
          end
          result, asked = dispatch_counting_probes(controller, :create, method: "POST", json: { user: { name: "Jo" } })
          expect(result.status).to eq(200)
          expect(asked).to eq(2)
        end

        # An unconfigured wrapper has no formats and so never wraps, and its
        # options carry no controller to derive a name from: asking for its
        # key raised, which ParamsWrapper itself never does with no formats.
        it "is skipped when ParamsWrapper wraps no format, even for a contract that would act on it" do
          controller = build_rootless_controller { optional :name, :string }
          result, asked = dispatch_counting_probes(controller, :update, method: "PATCH", json: { name: "Jo" })
          expect(result.status).to eq(200)
          expect(JSON.parse(result.body)).to eq("name" => "Jo")
          expect(asked).to eq(1)
        end

        it "runs when a rootless contract checks unknown keys" do
          controller = build_rootless_controller(wrap: "user") { optional :name, :string }
          result, asked = dispatch_counting_probes(controller, :update, method: "PATCH", json: { name: "Jo" })
          expect(result.status).to eq(200)
          expect(asked).to eq(2)
        end

        # The copy is dropped for a field of the wrapper's name whatever the
        # unknown: mode, so ignoring unknown keys must not skip the probe.
        it "runs for a scalar field named like the wrapper key under unknown: :ignore" do
          controller = build_rootless_controller(wrap: "feedback", unknown: :ignore) do
            optional :rating, :integer
            optional :feedback, :string
          end
          result, asked = dispatch_counting_probes(controller, :update, method: "PATCH", json: { rating: 5 })
          expect(result.status).to eq(200)
          expect(JSON.parse(result.body)).to eq("rating" => 5)
          expect(asked).to eq(2)
        end

        # permitted_params(:create) reads another action's contract, and by
        # the time an action body runs ParamsWrapper has wrapped — too late to
        # ask. So the gate is every contract on the controller, not only the
        # one covering the action being processed.
        it "runs for a contract read from another action than the one being processed" do
          controller = IntegrationHarness.build_controller do
            include Permittable

            wrap_parameters :user, format: [:json]
            permit_params(:create, unknown: :error) { required :name, :string }
            permit_params(:update, root: :user) { required :name, :string }

            def update
              render json: permitted_params(:create)
            end
          end
          result, asked = dispatch_counting_probes(controller, :update, method: "PATCH", json: { name: "Jo" })
          expect(result.status).to eq(200)
          expect(JSON.parse(result.body)).to eq("name" => "Jo")
          expect(asked).to eq(2)
        end
      end
    end

    # With Rails' default `wrap_parameters format: [:json]`, ParamsWrapper copies
    # a non-object JSON body under the wrapper key (`user: {}` with a model,
    # `user: {_json: ..}` without). A `root: :user` contract took that copy for
    # the client's envelope: a silent 200 with nothing permitted (or a 422 for
    # an `unknown` `_json` the client never sent), where the same request
    # without the wrapper is a 400 `user` missing.
    describe "a root: contract whose root is the wrapper key, sent a JSON body that is not an object" do
      before do
        ActiveRecord::Schema.define do
          create_table(:wrap_root_users) do |t|
            t.string :name
            t.integer :age
          end
        end
      end

      after { ActiveRecord::Base.connection.drop_table(:wrap_root_users, if_exists: true) }

      def build_wrapped_controller(base, model:, wrapped: true, **rule)
        stub_const("User", Class.new(ActiveRecord::Base) { self.table_name = "wrap_root_users" }) if model
        controller = Class.new(base) do
          include Permittable

          def self.controller_path
            "users"
          end

          wrap_parameters format: [:json] if wrapped
          permit_params(:update, root: :user, **rule) do
            optional :name, :string
            optional :age, :integer
          end

          def update
            render json: { permitted: permitted_params, violations: permittable_violations }
          end
        end
        stub_const("UsersController", controller)
      end

      [ActionController::Base, ActionController::API].each do |base|
        [true, false].each do |model|
          context "on #{base} #{model ? 'with' : 'without'} a model" do
            ['[{"name":"x"}]', '"x"', "5", "null"].each do |body|
              it "answers #{body} as the missing envelope it is in enforce mode, as without the wrapper" do
                controller = build_wrapped_controller(base, model: model, unknown: :error, enforce: true)
                result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", raw_json: body)
                expect(result.status).to eq(400), result.body
                expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "user", "code" => "missing" }])

                bare = build_wrapped_controller(base, model: model, wrapped: false, unknown: :error, enforce: true)
                expect(IntegrationHarness.dispatch(bare, :update, method: "PATCH", raw_json: body).body).to eq(result.body)
              end

              it "records #{body} as a violation in monitor mode, and refuses it under unknown: :ignore" do
                monitored = build_wrapped_controller(base, model: model, unknown: :error, mode: :monitor)
                result = IntegrationHarness.dispatch(monitored, :update, method: "PATCH", raw_json: body)
                expect(result.status).to eq(200)
                expect(JSON.parse(result.body)["violations"]).to eq([{ "param" => "user", "code" => "missing" }])

                ignoring = build_wrapped_controller(base, model: model, unknown: :ignore, enforce: true)
                expect(IntegrationHarness.dispatch(ignoring, :update, method: "PATCH", raw_json: body).status).to eq(400)
              end
            end

            # A query string or a path parameter lands in `params` beside `_json`,
            # but it is not part of the body: the body is still no object.
            it "answers a non-object body as missing with a query string or path parameter beside it" do
              controller = build_wrapped_controller(base, model: model, unknown: :error, enforce: true)
              [{ query: "locale=en" }, { path_params: { id: "1" } }, { query: "locale=en", path_params: { id: "1" } }].each do |extra|
                result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", raw_json: "5", **extra)
                expect(result.status).to eq(400), "for #{extra}: #{result.body}"
                expect(JSON.parse(result.body)["error"]["details"]).to eq([{ "param" => "user", "code" => "missing" }])
              end
            end

            it "answers under error_format :problem with the problem document" do
              Permittable.error_format = :problem
              controller = build_wrapped_controller(base, model: model, unknown: :error, enforce: true)
              result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", raw_json: "5")
              expect(result.status).to eq(400)
              expect(result.header("Content-Type")).to start_with("application/problem+json")
              expect(JSON.parse(result.body)).to include("title" => "Malformed request", "status" => 400)
            ensure
              Permittable.error_format = :envelope
            end

            it "leaves a root block that declares `_json` reading it, as a rootless contract does" do
              stub_const("User", Class.new(ActiveRecord::Base) { self.table_name = "wrap_root_users" }) if model
              controller = Class.new(base) do
                include Permittable

                def self.controller_path
                  "users"
                end

                wrap_parameters format: [:json]
                permit_params(:update, root: :user, unknown: :error, enforce: true) { optional :_json, :string }

                def update
                  render json: permitted_params
                end
              end
              stub_const("UsersController", controller)
              result = IntegrationHarness.dispatch(controller, :update, method: "PATCH", raw_json: '"x"')
              expect(result.status).to eq(200), result.body
              expect(JSON.parse(result.body)).to eq(model ? {} : { "_json" => "x" })
            end

            it "still accepts the client's own envelope, a plain object body and a form post" do
              controller = build_wrapped_controller(base, model: model, unknown: :error, enforce: true)
              envelope = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { user: { name: "x" } })
              expect([envelope.status, JSON.parse(envelope.body)["permitted"]]).to eq([200, { "name" => "x" }])
              plain = IntegrationHarness.dispatch(controller, :update, method: "PATCH", json: { name: "x" })
              expect([plain.status, JSON.parse(plain.body)["permitted"]]).to eq([200, { "name" => "x" }])
              form = IntegrationHarness.dispatch(controller, :update, method: "PATCH", params: "user[name]=x")
              expect([form.status, JSON.parse(form.body)["permitted"]]).to eq([200, { "name" => "x" }])
            end
          end
        end
      end
    end

    it "transform + finalize replace a params-mutating before_action end to end" do
      controller = IntegrationHarness.build_controller do
        include Permittable

        permit_params :create, root: :lease_addendum_form do
          required :resident_signatures, :string, transform: ->(v) { v.split("<<delimiter>>") }
          required :signer_names,        :string, transform: ->(v) { v.split(",") }

          finalize do |p|
            violate!("lease_addendum_form.signer_names", :length_mismatch) unless p[:signer_names].length == p[:resident_signatures].length
            p[:signatures] = p[:resident_signatures].zip(p[:signer_names]).map { |image, name| { image: image, full_name: name } }
            p.except(:resident_signatures, :signer_names)
          end
        end

        def create
          render json: permitted_params
        end
      end

      both = { lease_addendum_form: { resident_signatures: "i1<<delimiter>>i2", signer_names: "An,Binh" } }
      ok = IntegrationHarness.dispatch(controller, :create, method: "POST", params: both)
      expect(ok.status).to eq(200)
      expect(JSON.parse(ok.body)).to eq("signatures" => [{ "image" => "i1", "full_name" => "An" },
                                                         { "image" => "i2", "full_name" => "Binh" }])

      short = { lease_addendum_form: { resident_signatures: "i1<<delimiter>>i2", signer_names: "An" } }
      mismatch = IntegrationHarness.dispatch(controller, :create, method: "POST", params: short)
      expect(mismatch.status).to eq(422)
      expect(JSON.parse(mismatch.body)["error"]["details"])
        .to eq([{ "param" => "lease_addendum_form.signer_names", "code" => "length_mismatch" }])
    end
  end
end
