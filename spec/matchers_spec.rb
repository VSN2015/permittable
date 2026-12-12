require "open3"
require "rbconfig"
require "permittable/rspec"

RSpec.describe "Permittable RSpec matchers" do
  include Permittable::Matchers

  def failure_of
    yield
    raise "expected the matcher to fail"
  rescue RSpec::Expectations::ExpectationNotMetError => e
    e.message
  end

  let(:controller) do
    Class.new(FakeController) do
      include Permittable

      permit_params :create, :update, root: :user do
        required :email, :string, format: /@/
        optional :age,   :integer, in: 18..120
        optional :plan,  :string, in: %w[free pro], default: "free"
        optional :ssn,   :string, sensitive: true, virtual: true
        array    :tags,  of: :string, length: 0..10
        optional :address do
          required :city, :string
          optional :zip,  :string
        end
        array :line_items do
          required :sku, :string
        end
      end

      permit_params(:destroy) { optional :reason, :string }
    end
  end

  let(:single_contract_controller) do
    Class.new(FakeController) do
      include Permittable

      permit_params(:create) { required :name, :string }
    end
  end

  after { Permittable.filter_parameter_registry.reset! }

  it "passes for a declared field" do
    expect(controller).to permit_param(:email).for_action(:create)
  end

  it "checks the scalar type" do
    expect(controller).to permit_param(:age).for_action(:create).as(:integer)

    message = failure_of { expect(controller).to permit_param(:age).for_action(:create).as(:string) }
    expect(message).to include("type :string")
    expect(message).to include(":integer")
  end

  it "checks in:, format:, length:, and default:" do
    expect(controller).to permit_param(:age).for_action(:create).within(18..120)
    expect(controller).to permit_param(:email).for_action(:create).matching(/@/)
    expect(controller).to permit_param(:tags).for_action(:create).with_length(0..10)
    expect(controller).to permit_param(:plan).for_action(:create).with_default("free")

    message = failure_of { expect(controller).to permit_param(:age).for_action(:create).within(1..5) }
    expect(message).to include("in: 1..5")
  end

  it "compares with_default cast, so the declaration's own spelling passes, and reports what the spec wrote" do
    typed = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        optional :age,    :integer, default: "18"
        optional :day,    :date,    default: "2026-01-05"
        optional :opt_in, :boolean, default: "false"
        array    :ids,    of: :integer, default: %w[1 2]
        array :items, default: [{ "sku" => "a" }] do
          required :sku, :string
          optional :qty, :integer, default: 1
        end
      end
    end

    expect(typed).to permit_param(:age).with_default("18")
    expect(typed).to permit_param(:age).with_default(18)
    expect(typed).to permit_param(:day).with_default("2026-01-05")
    expect(typed).to permit_param(:day).with_default(Date.new(2026, 1, 5))
    expect(typed).to permit_param(:opt_in).with_default("false")
    expect(typed).to permit_param(:opt_in).with_default(false)
    expect(typed).to permit_param(:ids).with_default(%w[1 2])
    expect(typed).to permit_param(:items).with_default([{ sku: "a" }])

    message = failure_of { expect(typed).to permit_param(:age).with_default("19") }
    expect(message).to include('expected default: "19"')
    expect(message).to include("declares default: 18")
    message = failure_of { expect(typed).to permit_param(:age).with_default("nope") }
    expect(message).to include('expected default: "nope"')
  end

  it "reads a with_default that is absent on a nullable field as the nil the contract stores" do
    blank = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        optional :nickname, :string, nullable: true, default: ""
        optional :bio, :string, nullable: true, normalize: :strip, default: "   "
      end
    end

    expect(blank).to permit_param(:nickname).with_default("")
    expect(blank).to permit_param(:nickname).with_default(nil)
    expect(blank).to permit_param(:bio).with_default("  ")
  end

  it "reads a blank with_default on a nullable :json field as the nil the contract stores" do
    blank = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :prefs, :json, nullable: true, default: "" }
    end

    expect(blank).to permit_param(:prefs).with_default("")
    expect(blank).to permit_param(:prefs).with_default(nil)
    expect(failure_of { expect(blank).to permit_param(:prefs).with_default(theme: "dark") }).to include("expected default:")
  end

  it "reads a :json with_default as the contract reads its default:, with String or Symbol keys" do
    opaque = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        optional :prefs, :json, default: { theme: "dark" }
        optional :meta,  :json, default: { "k" => "v" }, transform: ->(h) { h.merge("t" => 1) }
      end
    end

    expect(opaque).to permit_param(:prefs).with_default(theme: "dark")
    expect(opaque).to permit_param(:prefs).with_default("theme" => "dark")
    expect(opaque).to permit_param(:meta).with_default(k: "v")
    message = failure_of { expect(opaque).to permit_param(:prefs).with_default(theme: "light") }
    expect(message).to include("expected default: #{{ theme: 'light' }.inspect}")
  end

  it "casts its argument on a copy, so a mutating normalize: cannot rewrite the spec's own literal" do
    squishy = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :plan, :string, normalize: ->(v) { v.strip! || v }, default: "free" }
    end
    literal = +"  free  "

    expect { expect(squishy).to permit_param(:plan).with_default(literal) }.not_to raise_error
    expect(literal).to eq("  free  ")
  end

  it "compares with_default against a transform: field's default: uncast, the way it is now stored" do
    reshaped = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :page_size, :string, transform: ->(v) { v.to_i }, default: 25 }
    end

    expect(reshaped).to permit_param(:page_size).with_default(25)
    message = failure_of { expect(reshaped).to permit_param(:page_size).with_default("25") }
    expect(message).to include('expected default: "25"')
    expect(message).to include("declares default: 25")
  end

  it "compares a :json with_default by key, so the authored spelling and the one the action reads both pass" do
    contract = Permittable::Contract.define do
      optional :prefs, :json, default: { theme: "dark", panes: [{ side: "left" }] }
      optional :flags, :json, default: { "beta" => true }
      optional :none,  :json, nullable: true, default: nil
    end
    expect(contract.call({}).params[:prefs]).to eq("theme" => "dark", "panes" => [{ "side" => "left" }])

    expect(contract).to permit_param(:prefs).with_default(theme: "dark", panes: [{ side: "left" }])
    expect(contract).to permit_param(:prefs).with_default("theme" => "dark", "panes" => [{ "side" => "left" }])
    expect(contract).to permit_param(:flags).with_default("beta" => true)
    expect(contract).to permit_param(:flags).with_default(beta: true)

    message = failure_of { expect(contract).to permit_param(:prefs).with_default(theme: "light") }
    expect(message).to include("expected default: #{{ theme: 'light' }.inspect}")
    expect(failure_of { expect(contract).to permit_param(:none).with_default({}) }).to include("declares default: nil")
  end

  # The contract stores in: members cast by the field's type, so the chain
  # casts its own argument the same way: `within` can repeat the declaration
  # as written, or name the values the runtime actually holds.
  it "checks within against the cast in: members, casting its own argument the same way" do
    contract = Permittable::Contract.define do
      optional :status, :string,  in: %i[draft published]
      optional :n,      :integer, in: %w[1 2 3]
    end
    expect(contract).to permit_param(:status).within(%i[draft published])
    expect(contract).to permit_param(:status).within(%w[draft published])
    expect(contract).to permit_param(:n).within([1, 2, 3])
    expect(contract).to permit_param(:n).within(%w[1 2 3])

    message = failure_of { expect(contract).to permit_param(:n).within(%w[1 2]) }
    expect(message).to include('expected in: ["1", "2"], but the contract declares in: [1, 2, 3]')
    message = failure_of { expect(contract).to permit_param(:n).within(%w[one]) }
    expect(message).to include("declares in: [1, 2, 3]")
  end

  it "reads within's argument exactly as the contract reads in: — a Hash as its keys, an allowlist as itself" do
    allowlist = Object.new
    def allowlist.include?(_value) = true
    registry = Class.new(Hash) { def include?(value) = value.to_s.start_with?("custom-") }.new
    registry[:unrelated] = 1
    contract = Permittable::Contract.define do
      optional :status, :string, in: { draft: 0, published: 1 }
      optional :sku,    :string, in: allowlist
      optional :tier,   :string, in: [nil, "pro"], nullable: true
      optional :code,   :string, in: registry
    end
    expect(contract).to permit_param(:status).within({ draft: 0, published: 1 })
    expect(contract).to permit_param(:status).within(%w[draft published])
    expect(contract).to permit_param(:sku).within(allowlist)
    expect(contract).to permit_param(:tier).within([nil, "pro"])
    # A Hash subclass overriding include? is opaque, so within compares it
    # as given — not by casting its keys, which would silently accept the
    # wrong values.
    expect(contract).to permit_param(:code).within(registry)
  end

  it "checks required and optional" do
    expect(controller).to permit_param(:email).for_action(:create).required
    expect(controller).to permit_param(:age).for_action(:create).optional

    message = failure_of { expect(controller).to permit_param(:age).for_action(:create).required }
    expect(message).to include("required")
  end

  it "checks virtual and sensitive flags" do
    expect(controller).to permit_param(:ssn).for_action(:create).virtual.sensitive
  end

  it "sees sensitive: on a child that inherited it from its container" do
    cascaded = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        optional :payment, sensitive: true do
          required :card_number, :string
          optional :id, :string, sensitive: false
        end
      end
    end
    expect(cascaded).to permit_param("payment.card_number").sensitive
    expect(failure_of { expect(cascaded).to permit_param("payment.id").sensitive })
      .to include("expected the field to be sensitive")
  end

  it "checks the nullable flag" do
    nullable = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        optional :nickname, :string, nullable: true
        optional :name, :string
      end
    end
    expect(nullable).to permit_param(:nickname).nullable
    expect(failure_of { expect(nullable).to permit_param(:name).nullable })
      .to include("expected the field to be nullable, but it is not")
  end

  it "checks an opaque :json field with as(:json)" do
    opaque = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :metadata, :json, length: 0..8 }
    end
    expect(opaque).to permit_param(:metadata).as(:json).optional.with_length(0..8)
    expect(failure_of { expect(opaque).to permit_param(:metadata).as(:string) })
      .to include("expected type :string, but the contract declares :json")
  end

  it "checks a format: preset by name, and a Regexp by value" do
    presets = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        required :email, :string, format: :email
        required :code,  :string, format: /\A[A-Z]{3}\z/
      end
    end
    expect(presets).to permit_param(:email).matching(:email)
    expect(presets).to permit_param(:code).matching(/\A[A-Z]{3}\z/)
    expect(failure_of { expect(presets).to permit_param(:email).matching(:uuid) })
      .to include("expected format: :uuid, but the contract declares format: :email")
    expect(failure_of { expect(presets).to permit_param(:code).matching(:uuid) })
      .to include("expected format: :uuid, but the contract declares format: /\\A[A-Z]{3}\\z/")
  end

  it "accepts a format: preset spelled as a String on either side" do
    presets = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        required :email, :string, format: "email"
        required :code,  :string, format: :uuid
      end
    end
    expect(presets).to permit_param(:email).matching("email")
    expect(presets).to permit_param(:email).matching(:email)
    expect(presets).to permit_param(:code).matching("uuid")
    expect(failure_of { expect(presets).to permit_param(:email).matching("uuid") })
      .to include("expected format: :uuid, but the contract declares format: :email")
    expect(permit_param(:email).matching("email").description).to eq(permit_param(:email).matching(:email).description)
  end

  it "checks arrays with as_array and an element type" do
    expect(controller).to permit_param(:tags).for_action(:create).as_array
    expect(controller).to permit_param(:tags).for_action(:create).as_array(of: :string)

    message = failure_of { expect(controller).to permit_param(:tags).for_action(:create).as(:string) }
    expect(message).to include("as_array")
  end

  it "resolves dotted paths through nested blocks and array blocks" do
    expect(controller).to permit_param("address.zip").for_action(:create).as(:string).optional
    expect(controller).to permit_param("line_items.sku").for_action(:create).required
  end

  it "fails for an undeclared field, listing what is declared" do
    message = failure_of { expect(controller).to permit_param(:admin).for_action(:create) }
    expect(message).to include(":admin")
    expect(message).to include("email")
    expect(message).to include("age")
  end

  it "supports not_to for undeclared fields, and explains a negated failure" do
    expect(controller).not_to permit_param(:admin).for_action(:create)

    message = failure_of { expect(controller).not_to permit_param(:email).for_action(:create) }
    expect(message).to include("not to permit")
  end

  describe "the negated form" do
    let(:with_admin) do
      Class.new(FakeController) do
        include Permittable

        permit_params(:create) { optional :admin, :boolean }
      end
    end

    it "refuses a negated qualifier instead of passing on a field it does permit" do
      expect { expect(with_admin).not_to permit_param(:admin).for_action(:create).required }
        .to raise_error(ArgumentError, /here: required.*ambiguous.*`to permit_param\(:admin\)\.for_action\(:create\)\.optional`/m)
      expect { expect(with_admin).not_to permit_param(:admin).for_action(:create).as(:string) }
        .to raise_error(ArgumentError, /here: as :string.*ambiguous/m)
    end

    it "refuses every narrowing chain, not only required and type" do
      chains = {
        as_array: ->(m) { m.as_array(of: :string) },
        optional: ->(m) { m.optional },
        within: ->(m) { m.within(1..2) },
        matching: ->(m) { m.matching(/x/) },
        with_length: ->(m) { m.with_length(1..2) },
        with_default: ->(m) { m.with_default(1) },
        virtual: ->(m) { m.virtual },
        sensitive: ->(m) { m.sensitive },
        nullable: ->(m) { m.nullable }
      }
      chains.each do |name, chain|
        expect { expect(with_admin).not_to chain.call(permit_param(:admin).for_action(:create)) }
          .to raise_error(ArgumentError, /ambiguous/), "expected not_to ...#{name} to raise"
      end
    end

    it "fails, rather than passing silently, when the action resolves to no rule" do
      message = failure_of { expect(with_admin).not_to permit_param(:admin).for_action(:craete) }
      expect(message).to include("not to permit :admin for #craete")
      expect(message).to include("no contract covering #craete")
    end

    it "fails when the subject declares no contracts at all" do
      empty = Class.new(FakeController) { include Permittable }
      message = failure_of { expect(empty).not_to permit_param(:admin) }
      expect(message).to include("declares no contracts")
    end

    it "resolves the subject before refusing qualifiers, so a wrong subject is reported first" do
      expect { expect(Class.new).not_to permit_param(:admin).required }
        .to raise_error(ArgumentError, /include Permittable/)
    end

    it "fails for a key under an opaque :json field, which lets any nested key through" do
      opaque = Class.new(FakeController) do
        include Permittable

        permit_params(:create, root: :user) do
          optional :meta, :json
          optional :settings do
            optional :prefs, :json
          end
        end
      end
      message = failure_of { expect(opaque).not_to permit_param("meta.admin") }
      expect(message).to include(%(not to permit "meta.admin"))
      expect(message).to include("opaque :json field :meta")
      expect(failure_of { expect(opaque).not_to permit_param("settings.prefs.admin") })
        .to include(%(opaque :json field "settings.prefs"))
      expect(failure_of { expect(opaque).not_to permit_param("user.meta.admin") })
        .to include(%(relative to root: :user, so write permit_param("meta.admin")))
    end

    it "fails for a root-prefixed path, naming the path relative to root:" do
      message = failure_of { expect(controller).not_to permit_param("user.email").for_action(:create) }
      expect(message).to include("relative to root: :user")
      expect(message).to include("permit_param(:email)")
      expect(failure_of { expect(controller).not_to permit_param("user.address.zip").for_action(:create) })
        .to include(%(permit_param("address.zip")))
    end

    it "still passes for an undeclared field on a resolved rule, and fails for a declared one" do
      expect(with_admin).not_to permit_param(:owner).for_action(:create)
      expect(failure_of { expect(with_admin).not_to permit_param(:admin).for_action(:create) })
        .to include("but the contract declares it")
    end
  end

  it "passes for a key under an opaque :json field, but will not check qualifiers it cannot see" do
    opaque = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :meta, :json }
    end
    expect(opaque).to permit_param("meta.admin")
    expect(failure_of { expect(opaque).to permit_param("meta.admin").as(:string) })
      .to include("inside the opaque :json field :meta, which declares nothing about its keys")
  end

  it "honours max_depth: below an opaque :json field, counting [n] as a level" do
    bounded = Class.new(FakeController) do
      include Permittable

      permit_params(:create, root: :user) do
        optional :meta, :json, max_depth: 1
        optional :deep, :json, max_depth: 3
      end
    end
    expect(bounded).to permit_param("meta.a")
    expect(bounded).not_to permit_param("meta.a.b")
    expect(failure_of { expect(bounded).to permit_param("meta.a.b") })
      .to include("deeper than the opaque :json field :meta allows (max_depth: 1)")
    expect(bounded).to permit_param("deep.list[0].x")
    expect(bounded).not_to permit_param("deep.list[0].x.y")
    expect(bounded).not_to permit_param("user.meta.a.b")
  end

  it "resets per-run state, so a reused matcher judges each subject afresh" do
    opaque = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :meta, :json }
    end
    plain = Class.new(FakeController) do
      include Permittable

      permit_params(:create) { optional :name, :string }
    end
    matcher = permit_param("meta.admin")
    expect(matcher.matches?(opaque)).to be(true)
    expect(matcher.does_not_match?(plain)).to be(true)
    expect(matcher.matches?(plain)).to be(false)
    expect(matcher.failure_message).to include("not declared")
  end

  it "reads the runtime's own [n] path form" do
    expect(controller).to permit_param("line_items[0].sku").for_action(:create)
    expect(failure_of { expect(controller).not_to permit_param("line_items[0].sku").for_action(:create) })
      .to include("the contract declares it")
    expect(failure_of { expect(controller).not_to permit_param("user.line_items[12].sku").for_action(:create) })
      .to include("relative to root: :user")
  end

  it "takes an [n] index only where the runtime does: once, on an array field" do
    shapes = Class.new(FakeController) do
      include Permittable

      permit_params(:create) do
        optional :items do
          required :sku, :string
        end
        optional :coupon, :string
        optional :meta, :json
        array :rows do
          array :cells, of: :integer
        end
      end
    end
    {
      "items[0].sku" => ":items is a nested hash, not an array",
      "coupon[2]" => ":coupon is a :string field, not an array",
      "meta[0].a" => ":meta is an opaque :json field, which takes a Hash, not an array",
      "rows[0][0].cells" => ":rows is an array of hashes, not an array of arrays",
      "rows[0].cells[0][1]" => "\"rows.cells\" is an array of :integer, not an array of arrays"
    }.each do |path, reason|
      expect(failure_of { expect(shapes).to permit_param(path) }).to include("but #{reason}")
      expect(shapes).not_to permit_param(path)
    end
    expect(shapes).to permit_param("rows[0].cells[1]").as_array(of: :integer)
    expect(shapes).to permit_param("meta.a[0][1].b")
  end

  it "fails a root-prefixed path with a hint, instead of listing what is declared" do
    message = failure_of { expect(controller).to permit_param("user.email").for_action(:create) }
    expect(message).to include("paths are relative to root: :user")
    expect(message).to include("permit_param(:email)")
  end

  it "rejects an empty or malformed dotted path with an ArgumentError" do
    ["", "a.", ".a", "a..b", "[0]", "a[x]", "a]"].each do |path|
      expect { expect(controller).to permit_param(path).for_action(:create) }
        .to raise_error(ArgumentError, /\APermittable: .*#{Regexp.escape(path.inspect)}/)
      expect { expect(controller).not_to permit_param(path).for_action(:create) }
        .to raise_error(ArgumentError, /\APermittable: /)
    end
  end

  it "says an array of hashes is one, instead of printing an empty of:" do
    message = failure_of { expect(controller).to permit_param(:line_items).for_action(:create).as_array(of: :string) }
    expect(message).to include("expected an array of :string, but :line_items is an array of hashes")
    expect(message).not_to include("of: :\n")
    expect(message).not_to end_with("of: :")

    message = failure_of { expect(controller).to permit_param(:line_items).for_action(:create).as(:string) }
    expect(message).to include(":line_items is an array of hashes")
  end

  it "reports a non-array field once, not also as an empty of:" do
    message = failure_of { expect(controller).to permit_param(:email).for_action(:create).as_array(of: :string) }
    expect(message).to include("expected an array field")
    expect(message).not_to include("of: :")
  end

  it "uses the action's matching rule, so different actions see different contracts" do
    expect(controller).to permit_param(:reason).for_action(:destroy)
    expect(controller).not_to permit_param(:email).for_action(:destroy)
  end

  it "works without for_action when the controller declares exactly one contract" do
    expect(single_contract_controller).to permit_param(:name).as(:string).required
  end

  it "demands for_action when several contracts are declared" do
    expect { expect(controller).to permit_param(:email) }
      .to raise_error(ArgumentError, /for_action/)
  end

  it "rejects a subject that does not include Permittable" do
    expect { expect(Class.new).to permit_param(:email) }
      .to raise_error(ArgumentError, /include Permittable/)
    expect { expect(Object.new).to permit_param(:email) }
      .to raise_error(ArgumentError, /include Permittable/)
  end

  it "accepts a controller instance, resolving through its class" do
    instance = controller.new(params: {})
    expect(instance).to permit_param(:email).for_action(:create).as(:string)
    expect(instance).not_to permit_param(:admin).for_action(:create)
  end

  it "asserts on a standalone Permittable::Contract with the same chains" do
    contract = Permittable::Contract.define(root: :user) do
      required :email, :string
      optional :age, :integer, in: 18..120
    end
    expect(contract).to permit_param(:age).as(:integer).within(18..120)
    expect(contract).to permit_param(:email).for_action(:anything).required
    expect(contract).not_to permit_param(:admin)
  end

  it "names a standalone Contract, not a controller, in permit_param's failure messages" do
    contract = Permittable::Contract.define { optional :a, :string }
    expect(failure_of { expect(contract).to permit_param(:b) })
      .to start_with("expected the contract to permit :b")
    expect(failure_of { expect(contract).not_to permit_param(:a) })
      .to start_with("expected the contract not to permit :a")
    expect(failure_of { expect(controller).to permit_param(:admin).for_action(:create) })
      .to start_with("expected the controller to permit :admin")
  end

  it "fails clearly when the action has no contract at all" do
    message = failure_of { expect(single_contract_controller).to permit_param(:name).for_action(:archive) }
    expect(message).to include("no contract")
  end

  it "describes itself readably" do
    matcher = permit_param(:age).for_action(:create).as(:integer).within(18..120)
    expect(matcher.description).to eq("permit :age (for #create) as :integer, in: 18..120")
    expect(permit_param(:nickname).nullable.description).to eq("permit :nickname nullable")
  end

  describe "accept_params / reject_params" do
    let(:users) do
      Class.new(FakeController) do
        include Permittable

        def self.name = "UsersController"

        permit_params :create, root: :user do
          required :name,  :string, length: 1..8
          required :email, :string, format: /@/
          optional :age,   :integer, in: 18..120
          optional :plan,  :string, in: %w[free pro], default: "free"
        end

        permit_params(:destroy) { required :reason, :string }
      end
    end

    let(:valid) { { user: { name: "Jo", email: "a@b.co", age: "30" } } }

    it "passes for a payload the contract accepts" do
      expect(users).to accept_params(valid).for_action(:create)
    end

    it "takes an upload for a :file field" do
      avatars = Class.new(FakeController) do
        include Permittable

        def self.name = "AvatarsController"
        permit_params(:create, root: :user) { required :avatar, :file }
      end
      upload = Rack::Test::UploadedFile.new(StringIO.new("png"), "image/png", original_filename: "a.png")
      expect(avatars).to accept_params({ user: { avatar: upload } }).for_action(:create)
      expect(avatars).to reject_params({ user: { avatar: "a.png" } }).for_action(:create)
    end

    it "asserts the cast, defaulted output with returning" do
      expect(users).to accept_params(valid).for_action(:create)
                                           .returning("name" => "Jo", "email" => "a@b.co", "age" => 30, "plan" => "free")
    end

    # Hash#== compares 30 with 30.0 and 10 with BigDecimal("10"), so a value
    # cast to the wrong type matched.
    context "when returning names a value of another type" do
      let(:typed) do
        Class.new(FakeController) do
          include Permittable

          def self.name = "TypedController"

          permit_params :create, root: :user do
            required :age, :float
            optional :price, :decimal
            optional :born, :date
            optional :at, :datetime
            optional :tags, :json
          end
        end
      end
      let(:payload) { { user: { age: "30", price: "10", born: "2020-01-02", tags: { n: "1" } } } }
      let(:exact) { { "age" => 30.0, "price" => BigDecimal("10"), "born" => Date.new(2020, 1, 2), "tags" => { "n" => "1" } } }

      it "passes for the exact types, nested hashes included" do
        expect(typed).to accept_params(payload).for_action(:create).returning(exact)
      end

      it "takes a Time, a DateTime or a TimeWithZone for the instant a :datetime field casts" do
        instant = Time.utc(2026, 1, 2, 3, 4, 5)
        sent = { user: { age: "1", at: "2026-01-02T03:04:05Z" } }
        [instant, instant.to_datetime, instant.in_time_zone("Tokyo")].each do |expected|
          expect(typed).to accept_params(sent).for_action(:create).returning("age" => 1.0, "at" => expected)
        end
        message = failure_of do
          expect(typed).to accept_params(sent).for_action(:create).returning("age" => 1.0, "at" => instant.to_date)
        end
        expect(message).to include("accepted them but returned")
      end

      it "fails for an Integer where the contract casts a Float or a Decimal, or a Time for a Date" do
        [exact.merge("age" => 30), exact.merge("price" => 10), exact.merge("born" => Time.utc(2020, 1, 2))].each do |wrong|
          message = failure_of { expect(typed).to accept_params(payload).for_action(:create).returning(wrong) }
          expect(message).to include("accepted them but returned")
        end
      end
    end

    it "explains an unexpected rejection by naming the violations" do
      message = failure_of do
        expect(users).to accept_params({ user: { name: "Jo" } }).for_action(:create)
      end
      expect(message).to include("expected UsersController to accept those params for #create")
      expect(message).to include("user.email (missing)")
    end

    it "explains a returning mismatch with the actual params" do
      message = failure_of do
        expect(users).to accept_params(valid).for_action(:create).returning("name" => "Jo")
      end
      expect(message).to include("accepted them but returned")
      expect(message).to include("plan")
    end

    it "passes for a payload the contract rejects, optionally naming the violation" do
      expect(users).to reject_params({ user: {} }).for_action(:create)
      expect(users).to reject_params({ user: { name: "Jo", email: "nope" } })
        .for_action(:create).with_violation("user.email", :format)
      expect(users).to reject_params({ user: {} }).for_action(:create)
                                                  .with_violation("user.name").with_violation("user.email", :missing)
    end

    it "explains a rejection that did not happen" do
      message = failure_of { expect(users).to reject_params(valid).for_action(:create) }
      expect(message).to include("expected UsersController to reject those params for #create")
      expect(message).to include("accepted them")
    end

    it "explains a rejection that happened for a different reason" do
      message = failure_of do
        expect(users).to reject_params({ user: {} }).for_action(:create).with_violation("user.age", :inclusion)
      end
      expect(message).to include("user.age (inclusion)")
      expect(message).to include("user.name (missing)")
    end

    it "reads the contract, not the rollout mode: a monitor-mode rule still rejects" do
      monitored = Class.new(FakeController) do
        include Permittable

        permit_params(:create, mode: :monitor) { required :a, :string }
      end
      expect(monitored).to reject_params({}).for_action(:create).with_violation("a", :missing)
    end

    it "refuses a qualifier that belongs to the other matcher instead of ignoring it" do
      expect { accept_params(valid).with_violation("user.name", :missing) }
        .to raise_error(ArgumentError, /with_violation.*reject_params/m)
      expect { reject_params({ user: {} }).returning("name" => "Jo") }
        .to raise_error(ArgumentError, /returning.*accept_params/m)
    end

    it "demands for_action when several contracts are declared, like permit_param" do
      expect { expect(users).to accept_params(valid) }
        .to raise_error(ArgumentError, /declares 2 contracts/)
    end

    it "works without for_action when there is exactly one contract" do
      single = Class.new(FakeController) do
        include Permittable

        permit_params(:create) { required :a, :string }
      end
      expect(single).to accept_params({ a: "x" })
      expect(single).to reject_params({})
    end

    it "labels the violation notification with the subject and action, never nil" do
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
        events << payload.slice(:controller, :action, :mode)
      end
      begin
        expect(users).to reject_params({ user: {} }).for_action(:create)
        contract = Permittable::Contract.define { required :a, :string }
        expect(contract).to reject_params({})
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
      expect(events).to eq([
                             { controller: "UsersController", action: "create", mode: :enforce },
                             { controller: "Permittable::Contract", action: "call", mode: :enforce }
                           ])
    end

    it "labels an anonymous ActionController subject too, whose controller_path is nil" do
      anonymous = Class.new(ActionController::Base) do
        include Permittable

        permit_params(:create) { required :a, :string }
      end
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
        events << payload[:controller]
      end
      begin
        expect(anonymous).to reject_params({})
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
      expect(events).to eq(["the controller"])
    end

    it "works on a standalone Contract too" do
      contract = Permittable::Contract.define { required :a, :integer }
      expect(contract).to accept_params({ a: "1" }).returning("a" => 1)
      expect(contract).to reject_params({ a: "x" }).with_violation("a", :invalid_type)
    end

    it "names an anonymous controller, not a contract, in its failure messages" do
      anonymous = Class.new(FakeController) do
        include Permittable

        permit_params(:create) { required :a, :string }
      end
      expect(failure_of { expect(anonymous).to reject_params({ a: "x" }) })
        .to start_with("expected the controller to reject those params")
      expect(failure_of { expect(anonymous).not_to reject_params({}) })
        .to start_with("expected the controller not to reject those params")

      contract = Permittable::Contract.define { required :a, :string }
      expect(failure_of { expect(contract).to reject_params({ a: "x" }) })
        .to start_with("expected the contract to reject those params")
    end

    it "runs a standalone Contract through its own #call, so an input #call refuses raises here too" do
      optional_only = Permittable::Contract.define { optional :id, :string }
      strict = Permittable::Contract.define { required :id, :string }

      [[{ "id" => "1" }], "garbage"].each do |input|
        expect { optional_only.call(input) }.to raise_error(ArgumentError, /expects a Hash/)
        expect { expect(optional_only).to accept_params(input) }.to raise_error(ArgumentError, /expects a Hash/)
        expect { expect(strict).to reject_params(input).with_violation("id", :missing) }
          .to raise_error(ArgumentError, /expects a Hash/)
      end
      expect(optional_only).to accept_params(nil).returning({})
    end

    it "instruments a standalone Contract exactly as Contract#call does" do
      contract = Permittable::Contract.define { required :a, :string }
      events = []
      subscriber = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") do |*, payload|
        events << payload.slice(:controller, :mode)
      end
      begin
        contract.call({})
        expect(contract).to reject_params({})
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
      expect(events).to eq([{ controller: "Permittable::Contract", mode: :enforce }] * 2)
    end

    it "matches a standalone Contract's own unknown: :error strictness — no top-level exemption" do
      contract = Permittable::Contract.define(unknown: :error) { required :a, :integer }
      expect(contract.call({ a: "1", controller: "x" }).invalid?).to be(true)

      expect(contract).to reject_params(a: "1", controller: "x").with_violation("controller", :unknown)
      expect(contract).not_to accept_params(a: "1", controller: "x")
    end

    describe "the negated form" do
      it "fails, rather than passing silently, when the action resolves to no rule" do
        message = failure_of { expect(users).not_to accept_params(valid).for_action(:craete) }
        expect(message).to include("expected UsersController not to accept those params for #craete")
        expect(message).to include("no contract covering #craete")

        message = failure_of { expect(users).not_to reject_params({ user: {} }).for_action(:craete) }
        expect(message).to include("not to reject those params for #craete")
        expect(message).to include("no contract covering #craete")
      end

      it "fails, rather than passing silently, when the subject declares no contracts" do
        empty = Class.new(FakeController) { include Permittable }
        message = failure_of { expect(empty).not_to accept_params(a: 1) }
        expect(message).to include("declares no contracts")
      end

      it "passes only on the opposite outcome" do
        expect(users).not_to accept_params({ user: {} }).for_action(:create)
        expect(users).not_to reject_params(valid).for_action(:create)

        message = failure_of { expect(users).not_to accept_params(valid).for_action(:create) }
        expect(message).to include("not to accept those params for #create, but it did")
        message = failure_of { expect(users).not_to reject_params({ user: {} }).for_action(:create) }
        expect(message).to include("not to reject those params for #create, but it did")
      end

      it "refuses a negated qualifier instead of passing on the wrong outcome" do
        expect { expect(users).not_to accept_params(valid).for_action(:create).returning("name" => "zzz") }
          .to raise_error(ArgumentError, /`not_to accept_params\(\.\.\.\)`.*returning.*ambiguous/m)
        expect { expect(users).not_to reject_params({ user: {} }).for_action(:create).with_violation("user.age", :inclusion) }
          .to raise_error(ArgumentError, /`not_to reject_params\(\.\.\.\)`.*with_violation.*ambiguous/m)
      end
    end

    it "resets per-run state, so a reused matcher reports the current run" do
      matcher = accept_params(valid).for_action(:craete)
      expect(failure_of { expect(users).to matcher }).to include("no contract covering #craete")

      message = failure_of { expect(users).to matcher.for_action(:create).returning("name" => "zzz") }
      expect(message).not_to include("no contract covering")
      expect(message).to include("accepted them but returned")
    end

    context "with a CSRF parameter renamed by request_forgery_protection_token" do
      # What ActionController::Base provides: a class-level setting with an
      # instance reader, which is what permittable_configured_csrf_key asks.
      let(:renamed) do
        Class.new(FakeController) do
          include Permittable

          class_attribute :request_forgery_protection_token, default: :csrf_token

          permit_params(:create, unknown: :error) { optional :name, :string }
        end
      end

      it "exempts the renamed token from unknown: :error, as the controller does at runtime" do
        expect(renamed).to accept_params(name: "x", csrf_token: "abc")
        expect(renamed).not_to reject_params(name: "x", csrf_token: "abc")
        expect(renamed.new(params: { name: "x", csrf_token: "abc" }).permittable_violations(:create)).to be_empty
      end

      it "no longer reports the renamed token as unknown" do
        message = failure_of do
          expect(renamed).to reject_params(name: "x", csrf_token: "abc").with_violation("csrf_token", :unknown)
        end
        expect(message).to include("to reject those params with csrf_token (unknown), but it accepted them")
      end

      it "still flags a key that is not the token" do
        expect(renamed).to reject_params(name: "x", other: "abc").with_violation("other", :unknown)
      end

      it "still exempts the default authenticity_token, which FORM_KEYS always covers" do
        expect(renamed).to accept_params(name: "x", authenticity_token: "abc")
      end

      it "reads the token off the controller class, so one with no token exempts only the default" do
        plain = Class.new(FakeController) do
          include Permittable

          permit_params(:create, unknown: :error) { optional :name, :string }
        end
        expect(plain).to accept_params(name: "x", authenticity_token: "abc")
        expect(plain).to reject_params(name: "x", csrf_token: "abc").with_violation("csrf_token", :unknown)
      end

      it "leaves a standalone Contract exempting nothing, a token name included" do
        contract = Permittable::Contract.define(unknown: :error) { optional :name, :string }
        expect(contract).to reject_params(name: "x", csrf_token: "abc").with_violation("csrf_token", :unknown)
        expect(contract).to reject_params(name: "x", authenticity_token: "abc").with_violation("authenticity_token", :unknown)
      end
    end

    # A real request never delivers a null array element: Rails' default
    # perform_deep_munge strips them from every array before Permittable
    # reads params. The matchers hand the payload to a bare host, so they
    # run it through the same normalization a request gets.
    context "with a null array element, as Rails' deep munge sees it" do
      let(:tagged) do
        Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            array :tags, of: :string, length: 2..2
            optional :json, :json
          end
        end
      end

      # Rails moved the class from ActionDispatch::Request::Utils to
      # ActionDispatch::Http::Utils (main). A rename the matchers do not know
      # fails here, loudly, rather than skipping the normalization.
      def rails_utils
        [("ActionDispatch::Http::Utils" if defined?(ActionDispatch::Http::Utils)),
         ("ActionDispatch::Request::Utils" if defined?(ActionDispatch::Request::Utils))]
          .compact.map { |name| Object.const_get(name) }.first or
          raise "neither ActionDispatch::Http::Utils nor ActionDispatch::Request::Utils exists"
      end

      def with_deep_munge(value)
        utils = rails_utils
        original = utils.perform_deep_munge
        utils.perform_deep_munge = value
        yield
      ensure
        utils.perform_deep_munge = original if utils
      end

      it "finds the normalizer where Rails main keeps it, ActionDispatch::Http::Utils" do
        real = rails_utils
        hide_const("ActionDispatch::Request::Utils")
        stub_const("ActionDispatch::Http::Utils", real)
        expect(tagged).to accept_params(tags: ["a", "b", nil]).for_action(:create).returning("tags" => %w[a b])
      end

      it "fails with a clear error, not a silent skip, when Rails keeps it nowhere known" do
        hide_const("ActionDispatch::Request::Utils")
        hide_const("ActionDispatch::Http::Utils")
        expect { accept_params(tags: %w[a b]).for_action(:create).matches?(tagged) }
          .to raise_error(/ActionDispatch::Http::Utils.*ActionDispatch::Request::Utils/)
      end

      # A bare ActionDispatch module (a stand-in, or a gem that namespaces under
      # it) is not actionpack's request code: nothing there to normalize with,
      # nothing renamed, so the payload goes through as given.
      it "does not mistake a bare ActionDispatch module for missing request code" do
        hide_const("ActionDispatch::Request")
        hide_const("ActionDispatch::Http::Utils")
        expect(defined?(ActionDispatch::Request)).to be_nil
        expect(tagged).to accept_params(tags: %w[a b]).for_action(:create).returning("tags" => %w[a b])
        expect(tagged).to reject_params(tags: ["a", nil]).for_action(:create).with_violation("tags[1]", :invalid_type)
      end

      it "still reads a Symbol value as a String when there is no normalizer to run" do
        hide_const("ActionDispatch::Request")
        hide_const("ActionDispatch::Http::Utils")
        stringy = Class.new(FakeController) do
          include Permittable

          permit_params(:create) { optional :status, :string, in: %w[active] }
        end
        expect(stringy).to accept_params(status: :active).for_action(:create).returning("status" => "active")
      end

      # A real request carries every scalar as a String; a spec writes
      # `status: :active`. The contract reads what the request would deliver.
      it "reads a Symbol value as the String a request carries" do
        statused = Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            optional :status, :string, in: %w[active]
            array :kinds, of: :string
            optional :meta, :json
          end
        end
        expect(statused).to accept_params(status: :active, kinds: %i[a b], meta: { list: [:x] })
          .for_action(:create).returning("status" => "active", "kinds" => %w[a b], "meta" => { "list" => ["x"] })
        expect(statused).to reject_params(status: :gone).for_action(:create).with_violation("status", :inclusion)
      end

      it "does not mutate a Symbol value in the payload it was given" do
        payload = { tags: %w[a b], json: { k: :v } }
        expect(tagged).to accept_params(payload).for_action(:create)
        expect(payload).to eq(tags: %w[a b], json: { k: :v })
      end

      it "leaves a Symbol value to a standalone Contract, which gets the payload as given" do
        contract = Permittable::Contract.define { optional :status, :string, in: %w[active] }
        expect(contract).to reject_params(status: :active).with_violation("status", :invalid_type)
      end

      it "drops the null before the contract sees it, as a request does" do
        expect(tagged).to accept_params(tags: ["a", "b", nil]).for_action(:create).returning("tags" => %w[a b])
        expect(tagged).to reject_params(tags: ["a", nil]).for_action(:create).with_violation("tags", :length)
        expect(tagged).not_to reject_params(tags: ["a", nil, "b"]).for_action(:create)
      end

      it "drops it inside a :json value too" do
        expect(tagged).to accept_params(tags: %w[a b], json: { list: [1, nil] }).for_action(:create)
                                                                                .returning("tags" => %w[a b], "json" => { "list" => [1] })
      end

      it "does not mutate the payload it was given" do
        payload = { tags: ["a", "b", nil] }
        expect(tagged).to accept_params(payload).for_action(:create)
        expect(payload).to eq(tags: ["a", "b", nil])
      end

      it "still sees the null when the app turned perform_deep_munge off" do
        with_deep_munge(false) do
          expect(tagged).to reject_params(tags: ["a", nil]).for_action(:create).with_violation("tags[1]", :invalid_type)
          expect(tagged).not_to accept_params(tags: ["a", "b", nil]).for_action(:create)
        end
      end

      it "normalizes an ActionController::Parameters payload like the equivalent Hash" do
        payload = ActionController::Parameters.new(tags: ["a", "b", nil])
        expect(tagged).to accept_params(payload).for_action(:create).returning("tags" => %w[a b])
      end

      # Rails turns a Hash with a :tempfile key into an UploadedFile. A payload
      # is written with Symbol keys, which a JSON or form request never has.
      it "does not read a Symbol :tempfile key as an upload" do
        files = Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            required(:doc) { required :tempfile, :string }
            required :tempfile, :string
            optional :meta, :json
          end
        end
        expect(files).to accept_params(doc: { tempfile: "abc" }, tempfile: "abc", meta: { tempfile: nil })
          .for_action(:create)
      end

      it "leaves a standalone Contract alone, where a null element is still invalid_type" do
        contract = Permittable::Contract.define { array :tags, of: :string }
        expect(contract).to reject_params(tags: ["a", nil]).with_violation("tags[1]", :invalid_type)
      end
    end

    # The failure message is printed into CI logs. The payload values it
    # echoes (the returned params, the expected `returning` hash) are redacted
    # by the same names that redact a request log.
    context "when a failure message would echo a sensitive value" do
      let(:account) do
        Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            required :email, :string
            optional :ssn, :string, sensitive: true
            optional :pin, :integer, sensitive: true
            optional :profile do
              optional :ssn, :string, sensitive: true
              optional :city, :string
            end
          end
        end
      end
      let(:payload) { { email: "a@b.co", ssn: "123-45-6789", pin: 4321, profile: { ssn: "987-65-4321", city: "Hue" } } }

      it "redacts them in the message for an accepted payload that was not meant to be" do
        message = failure_of { expect(account).to reject_params(payload).for_action(:create) }
        expect(message).to include("a@b.co", "Hue", "[FILTERED]")
        expect(message).not_to match(/123-45-6789|4321|987-65-4321/)
      end

      it "redacts a sensitive value in the expected `returning` hash it describes" do
        message = failure_of { expect(account).to accept_params(payload).for_action(:create).returning(email: "x", ssn: "000-11-2222") }
        expect(message).to include("[FILTERED]")
        expect(message).not_to match(/123-45-6789|000-11-2222|4321|987-65-4321/)
      end

      it "redacts a name that only the app's config.filter_parameters knows" do
        stub_const("Rails", double(application: double(config: double(filter_parameters: [:email]))))
        message = failure_of { expect(account).to reject_params(payload).for_action(:create) }
        expect(message).not_to include("a@b.co")
        expect(message).to include("Hue")
      end

      # The registry matches by substring, like Rails: `pin` redacts `shipping`.
      # Two values that differ only under redacted names print identically, so
      # the message names where they differ, never what they are.
      it "names the paths that differ when redaction makes the expected and actual look identical" do
        shipped = Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            optional :pin, :string, sensitive: true
            optional :shipping, :string
            optional :city, :string
          end
        end
        message = failure_of do
          expect(shipped).to accept_params(pin: "1", shipping: "x", city: "Hue").for_action(:create)
                                                                                .returning(pin: "2", shipping: "y", city: "Hue")
        end
        expect(message).to include("differs at: pin, shipping")
        expect(message).not_to match(/"[12xy]"/)
      end

      it "does not add a differs-at note when the printed values already differ" do
        message = failure_of do
          expect(account).to accept_params(payload).for_action(:create).returning(email: "other@b.co", ssn: "x")
        end
        expect(message).not_to include("differs at")
      end

      it "redacts the `returning` hash named by the negated-qualifier refusal" do
        expect { expect(account).not_to accept_params(payload).for_action(:create).returning(email: "x", ssn: "000-11-2222") }
          .to raise_error(ArgumentError) { |e|
            expect(e.message).to include("[FILTERED]")
            expect(e.message).not_to include("000-11-2222")
          }
      end

      # Permittable.filter_parameter_registry= only asks for #to_proc. A
      # registry that cannot say whether a name is in it still redacts: by
      # #names when it has them, by what its proc masks when it has neither.
      def with_registry(registry)
        account # declares its sensitive: fields while the real registry is installed
        original = Permittable.filter_parameter_registry
        Permittable.filter_parameter_registry = registry
        yield
      ensure
        Permittable.filter_parameter_registry = original
      end

      it "redacts by #names when a swapped-in registry has no #include?" do
        named = Class.new do
          def names = %w[SSN pin]
          def to_proc = ->(_key, _value) {}
        end.new
        with_registry(named) do
          message = failure_of { expect(account).to reject_params(payload).for_action(:create) }
          expect(message).to include("a@b.co", "Hue", "[FILTERED]")
          expect(message).not_to match(/123-45-6789|4321|987-65-4321/)
        end
      end

      it "redacts with the registry's proc when it has neither #include? nor #names" do
        bare = Class.new do
          def to_proc = ->(key, value) { value.replace("[FILTERED]") if value.is_a?(String) && key.to_s.include?("ssn") }
        end.new
        with_registry(bare) do
          message = failure_of { expect(account).to reject_params(payload).for_action(:create) }
          expect(message).to include("a@b.co")
          expect(message).not_to match(/123-45-6789|987-65-4321/)
          expect(accept_params(payload).for_action(:create).returning(email: "x").description).to include("returning")
        end
      end

      # Rails' own filters can be scoped to the path a request logs: "payment.number"
      # matches under the root, not on the bare field. The message filters
      # the way the log does, so the root goes back around the hash first.
      context "under a root: contract" do
        let(:payments) do
          Class.new(FakeController) do
            include Permittable

            permit_params(:create, root: :payment) do
              optional :number, :string
              optional :code, :string
              optional :city, :string
            end
          end
        end
        let(:charge) { { payment: { number: "4111111111111111", code: "123", city: "Hue" } } }

        def with_app_filters(*filters, &)
          stub_const("Rails", double(application: double(config: double(filter_parameters: filters))))
          yield
        end

        it "applies a scoped string filter" do
          with_app_filters("payment.number") do
            message = failure_of { expect(payments).to reject_params(charge).for_action(:create) }
            expect(message).to include("Hue", "123")
            expect(message).not_to include("4111111111111111")
          end
        end

        it "applies a scoped regexp filter" do
          with_app_filters(/\Apayment\.code\z/) do
            message = failure_of { expect(payments).to reject_params(charge).for_action(:create) }
            expect(message).to include("4111111111111111", "Hue")
            expect(message).not_to include('"123"')
          end
        end

        it "applies to a standalone Contract with a root: too" do
          contract = Permittable::Contract.define(root: :payment) { optional :number, :string }
          with_app_filters("payment.number") do
            message = failure_of { expect(contract).to reject_params(payment: { number: "4111111111111111" }) }
            expect(message).not_to include("4111111111111111")
          end
        end

        it "applies to the returning hash in the negated-qualifier refusal" do
          with_app_filters("payment.number") do
            matcher = accept_params(charge).for_action(:create).returning(number: "4111111111111111", city: "Hue")
            expect { matcher.does_not_match?(payments) }.to raise_error(ArgumentError) { |e|
              expect(e.message).to include("Hue")
              expect(e.message).not_to include("4111111111111111")
            }
          end
        end

        # The root itself is a filtered name: the whole hash is masked, and the
        # only path left to name is the root.
        it "names the root when the filter masks the whole hash" do
          secrets = Class.new(FakeController) do
            include Permittable

            permit_params(:create, root: :password) { optional :value, :string }
          end
          with_app_filters(:password) do
            message = failure_of do
              expect(secrets).to accept_params(password: { value: "a" }).for_action(:create).returning(value: "b")
            end
            expect(message).to include("differs at: password")
            expect(message).not_to match(/differs at: *\z/)
            expect(message).not_to match(/"[ab]"/)
          end
        end

        it "lets the qualifier error win for a subject that cannot answer respond_to?" do
          matcher = accept_params(charge).for_action(:create).returning(number: "4111111111111111")
          expect { matcher.does_not_match?(BasicObject.new) }.to raise_error(ArgumentError, /cannot take qualifiers/)
        end

        it "applies to the returning hash in the description once the rule is resolved" do
          with_app_filters("payment.number") do
            matcher = accept_params(charge).for_action(:create).returning(number: "4111111111111111")
            matcher.matches?(payments)
            expect(matcher.description).not_to include("4111111111111111")
          end
        end
      end

      it "redacts inside an ActionController::Parameters returning, top level or nested" do
        account # registers its sensitive: names
        top = ActionController::Parameters.new(email: "x", ssn: "000-11-2222")
        nested = { email: "x", profile: ActionController::Parameters.new(ssn: "000-33-4444", city: "Hue") }
        [top, nested].each do |returning|
          description = accept_params(payload).for_action(:create).returning(returning).description
          expect(description).to include("[FILTERED]")
          expect(description).not_to match(/000-11-2222|000-33-4444/)
        end
      end

      # The note names where two redacted hashes differ. It stops at the
      # redaction boundary: a name or an index below a masked key is as
      # secret as the value.
      it "does not walk below a redacted key when it names where the hashes differ" do
        vault = Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            optional :credentials, :json, sensitive: true
            optional :city, :string
          end
        end
        actual = { credentials: { sk_live_AAAA: "x", secret: [1, 2, 3, 4] }, city: "Hue" }
        expected = { credentials: { sk_live_AAAA: "y", secret: [1, 2, 3, 5] }, city: "Hue" }
        message = failure_of { expect(vault).to accept_params(actual).for_action(:create).returning(expected) }
        expect(message).to include("differs at: credentials")
        expect(message).not_to match(/sk_live_AAAA|secret|\[3\]/)
      end

      it "names a path below an app-filtered key by the key alone" do
        stub_const("Rails", double(application: double(config: double(filter_parameters: [:token]))))
        keyed = Class.new(FakeController) do
          include Permittable

          permit_params(:create) do
            optional(:auth) { optional :token, :json }
          end
        end
        message = failure_of do
          expect(keyed).to accept_params(auth: { token: { sk_live_BBBB: "x" } }).for_action(:create)
                                                                                .returning(auth: { token: { sk_live_BBBB: "y" } })
        end
        expect(message).to include("differs at: auth.token")
        expect(message).not_to include("sk_live_BBBB")
      end

      # ActiveSupport before 7 does not load ActiveSupport::ParameterFilter
      # until something asks (Rails 6.1 with no ActionDispatch::Request loaded),
      # so there is no constant to find. Newer versions load it with
      # active_support, where this passes either way.
      it "loads ActiveSupport::ParameterFilter itself when the app's filter_parameters need it" do
        script = <<~RUBY
          require "logger"
          require "active_support"
          require "active_support/core_ext/hash"
          require "active_support/core_ext/string"
          require "active_support/core_ext/module"
          require "permittable"
          require "permittable/rspec"
          module Rails
            def self.application = Struct.new(:config).new(Struct.new(:filter_parameters).new([:email]))
          end
          klass = Class.new do
            include Permittable
            def self.permit_rule_for(*) = permittable_contracts.first
            permit_params(:create) { optional :email, :string }
          end
          matcher = Object.new.extend(Permittable::Matchers).reject_params(email: "a@b.co").for_action(:create)
          matcher.matches?(klass)
          print matcher.failure_message
        RUBY
        out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)
        expect(status).to be_success, err
        expect(out).to include("[FILTERED]")
        expect(out).not_to include("a@b.co")
      end

      it "leaves the matching itself untouched: the real values are still compared" do
        expect(account).to accept_params(payload).for_action(:create)
                                                 .returning("email" => "a@b.co", "ssn" => "123-45-6789", "pin" => 4321,
                                                            "profile" => { "ssn" => "987-65-4321", "city" => "Hue" })
      end
    end

    # Documented in the README: the matchers run without a request, so there is
    # no route to read path parameters from. A real PATCH /widgets/7 carries
    # id in the URL and is accepted; the matcher is given only the payload.
    it "reports a payload id as unknown, because it has no route to exempt path parameters" do
      widgets = Class.new(FakeController) do
        include Permittable

        permit_params(:update, unknown: :error) { optional :name, :string }
      end
      expect(widgets).to reject_params(id: "7", name: "x").for_action(:update).with_violation("id", :unknown)
      expect(widgets).to accept_params(name: "x").for_action(:update)
    end

    it "describes itself readably" do
      expect(accept_params({}).for_action(:create).description).to eq("accept those params for #create")
      expect(reject_params({}).with_violation("a", :missing).description)
        .to eq("reject those params with a (missing)")
    end
  end
end
