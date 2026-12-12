RSpec.describe Permittable::Generator do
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

  # Evaluate a generated draft in a throwaway controller class, the way a
  # developer pasting it would, and hand back the resolved create rule. A
  # draft that raises here is a draft that breaks the controller it is pasted
  # into.
  def load_draft(draft)
    expect(draft).to be_a(String)
    klass = permittable_class { class_eval(draft) }
    klass.permit_rule_for("create")
  end

  # A model known only by its name: all the root choice reads from it.
  def named_model(name)
    Class.new.tap { |klass| klass.define_singleton_method(:name) { name } }
  end

  describe ".scan" do
    it "extracts the root and scalar keys from a require().permit() call" do
      scan = described_class.scan("params.require(:user).permit(:name, :age)")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name age])
      expect(scan).to be_found
    end

    it "handles a rootless params.permit call" do
      scan = described_class.scan("params.permit(:q, :page)")
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[q page])
    end

    it "classifies `key: []` as an array and `key: [:a, :b]` as nested" do
      scan = described_class.scan("params.require(:user).permit(:name, tag_names: [], address: [:city, :zip])")
      expect(scan.scalars).to eq(%i[name])
      expect(scan.arrays).to eq(%i[tag_names])
      expect(scan.nested).to eq(address: %i[city zip])
    end

    it "merges multiple permit calls for the same root" do
      source = <<~RUBY
        def create
          User.create!(params.require(:user).permit(:name))
        end

        def update
          user.update!(params.require(:user).permit(:name, :age))
        end
      RUBY
      scan = described_class.scan(source)
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name age])
    end

    it "parses a multiline permit call" do
      source = <<~RUBY
        params.require(:user).permit(
          :name,
          :age,
          tag_names: []
        )
      RUBY
      scan = described_class.scan(source)
      expect(scan.scalars).to eq(%i[name age])
      expect(scan.arrays).to eq(%i[tag_names])
    end

    it "records arguments it cannot parse instead of guessing" do
      scan = described_class.scan("params.require(:user).permit(:name, *extra_keys)")
      expect(scan.scalars).to eq(%i[name])
      expect(scan.unparsed).to eq(["*extra_keys"])
    end

    it "accepts string-keyed permit arguments, at the top level and inside nested lists" do
      scan = described_class.scan(%q{params.require(:user).permit("name", 'age', address: ["city", :zip])})
      expect(scan.scalars).to eq(%i[name age])
      expect(scan.nested).to eq(address: %i[city zip])
      expect(scan.unparsed).to eq([])
    end

    it "keeps mismatched quotes unparsed rather than guessing" do
      scan = described_class.scan(%q{params.permit(:ok, "broken')})
      expect(scan.scalars).to eq(%i[ok])
      expect(scan.unparsed).not_to be_empty
    end

    it "reports found? false when the source has no permit calls" do
      expect(described_class.scan("def index; end")).not_to be_found
    end
  end

  # Parentheses are optional in Ruby, and older controllers often leave them
  # off. The scanner required them, so `permit :name, :email` matched
  # nothing: the call vanished, its virtual keys with it, and the draft fell
  # back to columns alone without a word.
  describe ".scan of calls written without parentheses" do
    it "reads a paren-less permit" do
      scan = described_class.scan(<<~RUBY)
        def user_params
          params.require(:user).permit :name, :email, :password_confirmation
        end
      RUBY
      expect([scan.calls, scan.root, scan.scalars]).to eq([1, :user, %i[name email password_confirmation]])

      scan = described_class.scan("params.require(:user).permit :name if admin?")
      expect(scan.scalars).to eq(%i[name])
    end

    it "follows a paren-less call across lines that end in a comma or sit inside brackets" do
      scan = described_class.scan(<<~RUBY)
        params.require(:user).permit :name,
                                     tags: [],
                                     address: [
                                       :city,
                                       :zip
                                     ]
        do_something_else(:not_a_field)
      RUBY
      expect(scan.scalars).to eq(%i[name])
      expect(scan.arrays).to eq(%i[tags])
      expect(scan.nested).to eq(address: %i[city zip])
    end

    it "ends a paren-less call at its line, even with a comment after it" do
      scan = described_class.scan(<<~RUBY)
        params.require(:user).permit :name # the display name
        audit :not_a_field
      RUBY
      expect(scan.scalars).to eq(%i[name])
    end

    it "never reads a trailing modifier as an argument, or quotes it in a TODO" do
      scan = described_class.scan("params.require(:user).permit if admin?")
      expect([scan.calls, scan.unparsed]).to eq([0, []])
      scan = described_class.scan(<<~RUBY)
        params.require(:user).permit :name
        params.require(:address).permit :city if admin?
      RUBY
      expect(scan.root).to eq(:user)
      expect(scan.other_envelopes).to eq(address: ["params.require(:address).permit :city"])
    end

    it "reads a paren-less expect" do
      scan = described_class.scan("params.expect user: [:name, :age]")
      expect([scan.root, scan.scalars]).to eq([:user, %i[name age]])
    end

    it "reads no field out of a paren-less call whose arguments hold a method call, and keeps it as a TODO" do
      scan = described_class.scan("params.require(:user).permit :name, *policy(record).extra")
      expect([scan.calls, scan.root, scan.scalars, scan.unparsed]).to eq([0, :user, [], []])
      expect(scan.unread).to eq(["params.require(:user).permit :name, *policy(record).extra"])
      expect(scan).to be_found
    end
  end

  describe ".scan of a permit call it cannot read" do
    # Where such a call ends is a guess, so no field is read out of it: it is a
    # TODO, never a half-read field list.
    {
      "a parenthesis inside a string" =>
        "params.require(:user).permit(:name, f(\"(\"))\nhelper_method :a, :admin, :b\nlog \")\"",
      "a parenthesis in a later string" => "params.require(:user).permit(:name, f(x), y: \")\", :email)",
      "a paren-less call over two lines" => "params.require(:user).permit :name,\n  *policy(record).extra",
      "a call wrapped in another call" => "respond_with(params.require(:user).permit :name, :email)",
      "a call inside a list" => "x = [params.require(:user).permit :name, :admin]",
      "a method call in the parentheses" => "params.permit(:name, *policy(a, b).keys)"
    }.each do |label, source|
      it "drafts no field from #{label}, only a TODO" do
        scan = described_class.scan(source)
        expect([scan.scalars, scan.unparsed, scan.calls]).to eq([[], [], 0])
        expect(scan.unread.size).to eq(1)
        expect(scan.unread.first).to include("params")
      end
    end

    {
      "parenthesised" => "params.expect(user: [:name, *policy(a).keys])",
      "paren-less" => "params.expect user: [:name, *policy(a).keys]"
    }.each do |label, source|
      it "keeps a #{label} expect call with a method call in it as a TODO, with its root and no field" do
        scan = described_class.scan(source)
        expect([scan.root, scan.scalars, scan.calls]).to eq([:user, [], 0])
        expect(scan.unread).to eq([source])
      end
    end

    {
      "a nested [] lookup" => ["params[:user][:profile].permit(:bio)", nil],
      "dig" => ["params.dig(:user).permit(:name)", :user],
      "dig of two keys" => ["params.dig(:user, :profile).permit(:name)", nil],
      "a method on params" => ["params.except(:id).permit(:name)", nil],
      "a chain over several lines" => ["params\n  .dig(:user)\n  .permit(:name)", :user],
      "a fetch with a method call in its default" => ["params.fetch(:user, default(1)).permit(:name)", nil],
      "a paren-less permit after a chain" => ["params.dig(:user).permit :name", :user]
    }.each do |label, (source, root)|
      it "keeps #{label} as a TODO, with no field, and counts its root only when it is one plain key" do
        scan = described_class.scan(source)
        expect([scan.root, scan.scalars, scan.calls, scan.unread.size]).to eq([root, [], 0, 1])
        expect(scan.unread.first).to start_with("params")
      end
    end

    it "does not count a call twice, or call a permit with no arguments unread" do
      expect(described_class.scan("params.require(:user).permit(:name)").unread).to eq([])
      expect(described_class.scan("params.require(:user).permit\nparams.dig(:a).permitted?").unread).to eq([])
    end

    it "shortens a long call to its first line, and keeps it beside the readable ones" do
      scan = described_class.scan("params.require(:user).permit(:q)\nparams.require(:user).permit(*#{'x' * 200}(1))")
      expect(scan.scalars).to eq(%i[q])
      expect(scan.unread.first.length).to be <= 83
      expect(scan.unread.first).to end_with("...")
    end

    it "keeps the call's own TODO beside a readable one" do
      both = described_class.scan("params.require(:user).permit(:name)\nparams.require(:user).permit(*policy(@u).keys)")
      expect([both.scalars, both.unread.size]).to eq([%i[name], 1])
    end
  end

  describe ".scan of a root spelled as a String" do
    it "reads require(\"user\") and require('user') like require(:user)" do
      scan = described_class.scan('params.require("user").permit(:name, :email)')
      expect([scan.root, scan.scalars]).to eq([:user, %i[name email]])
      expect(described_class.scan("params.require('user').permit :name").root).to eq(:user)
      # Not a key a contract root can name: skipped, not guessed.
      expect(described_class.scan('params.require("user name").permit(:name)').calls).to eq(0)
    end
  end

  describe ".scan of a root looked up without require" do
    it "reads a lookup with a default when the root is spelled as a String" do
      ['params["user"]&.permit(:name)', "params['user']&.permit(:name)", 'params.fetch("user", {}).permit(:name)',
       "params.fetch('user', {}).permit(:name)", 'params.fetch("user") { {} }.permit(:name)'].each do |source|
        expect(described_class.scan(source).default_roots).to eq([:user]), source
      end
      expect(described_class.scan('params["user"].permit(:name)').default_roots).to eq([])
      expect(described_class.scan('params.require("user").permit(:name)').default_roots).to eq([])
    end

    {
      "[]" => "params[:user].permit(:name, :age)",
      "fetch with a default" => "params.fetch(:user, {}).permit(:name, :age)",
      "fetch" => "params.fetch(:user).permit(:name, :age)",
      "a safe-navigated permit" => "params.require(:user)&.permit(:name, :age)",
      "a safe-navigated params and require" => "params&.require(:user).permit(:name, :age)",
      "a safe-navigated params, require and permit" => "params&.require(:user)&.permit(:name, :age)",
      "a safe-navigated params and fetch" => "params&.fetch(:user, {}).permit(:name, :age)",
      "a safe-navigated params and expect" => "params&.expect(user: [:name, :age])"
    }.each do |label, source|
      it "reads #{label} as the same root and fields as require(:user).permit" do
        scan = described_class.scan(source)
        expect([scan.calls, scan.root, scan.scalars]).to eq([1, :user, %i[name age]])
      end
    end

    it "reads a safe-navigated params.permit as the rootless call" do
      expect(described_class.scan("params&.permit(:name)").scalars).to eq(%i[name])
    end

    it "gives [] and require no comma tail, as a fetch default has" do
      expect(described_class.scan("params[:user, :x].permit(:name)").calls).to eq(0)
      expect(described_class.scan("params.require(:user, :profile).permit(:name)").calls).to eq(0)
      expect(described_class.scan("foo(params[:a, b], c).permit(:x)").calls).to eq(0)
    end

    it "does not close a [ lookup with a parenthesis" do
      expect(described_class.scan("params[:user).permit(:name)").calls).to eq(0)
    end

    it "reads a fetch with a block default like one with a default argument" do
      scan = described_class.scan("params.fetch(:user) { {} }.permit(:name)")
      expect([scan.calls, scan.root, scan.scalars, scan.default_roots, scan.unread]).to eq([1, :user, %i[name], [:user], []])
      expect(described_class.scan("params.fetch(:user) { |k| { k => 1 } }.permit(:name)").default_roots).to eq([:user])
    end

    it "notes the missing root of an unreadable call too, when its root wins" do
      expect(described_class.scan("params.fetch(:post, {}).permit(policy(x).keys)").default_roots).to eq([:post])
      expect(described_class.scan("params[:post]&.permit(f(x))").default_roots).to eq([:post])
      expect(described_class.scan("params.require(:post).permit(f(x))").default_roots).to eq([])
    end

    it "notes that a safe-navigated permit after a [] lookup answered a request without the root" do
      expect(described_class.scan("params[:user]&.permit(:name)").default_roots).to eq([:user])
      expect(described_class.scan("params[:user].permit(:name)").default_roots).to eq([])
      expect(described_class.scan("params.require(:user)&.permit(:name)").default_roots).to eq([])
    end

    # Four times the input takes about four times as long when the scan is
    # linear and sixteen when it is quadratic; a ratio, not a clock limit, so
    # a loaded machine does not fail it.
    it "scans many unclosed lookups and unreadable calls in near-linear time" do
      seconds = lambda do |piece, times|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        described_class.scan(piece * times)
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end
      ["params[:a, b] ", "params.permit :a, f(x) ", "params.permit(x(", "params.permit(x(1)) ", "params.params.",
       "params.dig(x"].each do |piece|
        seconds.call(piece, 100)
        expect(seconds.call(piece, 3200)).to be < 8 * [seconds.call(piece, 800), 0.05].max
      end
    end

    it "notes that a fetch with a default answered a request without the root" do
      expect(described_class.scan("params.fetch(:user, {}).permit(:name)").default_roots).to eq([:user])
      expect(described_class.scan("params.fetch(:user).permit(:name)").default_roots).to eq([])
      expect(described_class.scan("params.require(:user).permit(:name)").default_roots).to eq([])
    end

    it "keeps permit! visible as an unreadable argument, never as a field list" do
      scan = described_class.scan("params.require(:user).permit!")
      expect([scan.calls, scan.root, scan.scalars, scan.unparsed]).to eq([1, :user, [], ["permit!"]])
    end
  end

  describe ".scan of a receiver that only ends in `params`" do
    it "does not read user_params.permit as a rootless params.permit" do
      scan = described_class.scan(<<~RUBY)
        def user_params = params.require(:user)
        def create_params = user_params.permit(:name, :email)
      RUBY
      expect(scan.calls).to eq(0)
      expect(scan.scalars).to eq([])
    end

    it "keeps the root of the real call beside a helper that only ends in params" do
      scan = described_class.scan(<<~RUBY)
        def create_params = user_params.permit(:name, :email, :password_confirmation)
        def user_params = params.require(:user).permit(:name, :email)
      RUBY
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name email])
      expect(scan.calls).to eq(1)
    end

    it "does not read user_params.expect as a rootless params.expect" do
      scan = described_class.scan("def create_params = user_params.expect(:name, :email)")
      expect(scan.calls).to eq(0)
      expect(scan.scalars).to eq([])
    end

    it "does not read an instance or global variable named like params" do
      scan = described_class.scan("@params.permit(:name)\n$params.expect(:email)\n@user_params.permit(:age)")
      expect(scan.calls).to eq(0)
    end

    it "reads @_params, the ivar Rails keeps the controller's params in, but not a lookalike" do
      scan = described_class.scan("@_params.require(:user).permit(:name)\n@_params.expect(user: [:email])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name email])
      expect(scan.calls).to eq(2)

      expect(described_class.scan("@@_params.permit(:a)\nx@_params.permit(:b)\n@my_params.permit(:c)").calls).to eq(0)
    end

    it "still reads params behind an explicit receiver or at the start of a line" do
      scan = described_class.scan("self.params.require(:user).permit(:name)\n  params.expect(user: [:email])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name email])
      expect(scan.calls).to eq(2)
    end
  end

  describe ".scan of Rails 8 params.expect calls" do
    it "reads the required root envelope and its scalar keys" do
      scan = described_class.scan("params.expect(user: [:name, :age])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name age])
      expect(scan).to be_found
    end

    it "classifies arrays, nested hashes, and arrays of hashes inside the envelope" do
      scan = described_class.scan(<<~RUBY)
        params.expect(user: [:name, tag_names: [], address: [:city, :zip], line_items: [[:sku, :quantity]]])
      RUBY
      expect(scan.scalars).to eq(%i[name])
      expect(scan.arrays).to eq(%i[tag_names])
      expect(scan.nested).to eq(address: %i[city zip])
      expect(scan.nested_arrays).to eq(line_items: %i[sku quantity])
    end

    it "reads a rootless expect as scalars, like a filter contract" do
      scan = described_class.scan("params.expect(:q, :page)")
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[q page])
    end

    it "keeps route params alongside an envelope visible instead of drafting them as fields" do
      scan = described_class.scan("params.expect(:id, user: [:name])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name])
      expect(scan.route_params).to eq([":id"])
      expect(scan.unparsed).to eq([])
    end

    it "keeps a second envelope visible rather than flattening it into the first" do
      scan = described_class.scan("params.expect(user: [:name], address: [:city])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name])
      expect(scan.other_envelopes).to eq(address: ["address: [:city]"])
      expect(scan.unparsed).to eq([])
    end

    it "does not mistake an array-of-scalars root for an envelope" do
      scan = described_class.scan("params.expect(tag_names: [])")
      expect(scan.root).to be_nil
      expect(scan.arrays).to eq(%i[tag_names])
    end

    it "reads no field from a call whose arguments contain a method call, rather than half-reading it" do
      scan = described_class.scan("params.expect(user: [:name, *extra_keys()])")
      expect([scan.scalars, scan.unread]).to eq([[], ["params.expect(user: [:name, *extra_keys()])"]])
    end

    it "merges expect and permit calls from the same controller" do
      scan = described_class.scan(<<~RUBY)
        def create
          params.expect(user: [:name])
        end

        def update
          params.require(:user).permit(:email)
        end
      RUBY
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name email])
      expect(scan.calls).to eq(2)
    end

    it "still leaves an unrecognised argument shape unparsed" do
      scan = described_class.scan("params.expect(user: [:name, weird: { a: 1 }])")
      expect(scan.scalars).to eq(%i[name])
      expect(scan.unparsed).to eq(["weird: { a: 1 }"])
    end
  end

  describe ".draft from an expect scan" do
    it "drafts an array of hashes with no TODO, because the syntax says so" do
      draft = described_class.draft(scan: described_class.scan("params.expect(order: [:ref, line_items: [[:sku]]])"))
      expect(draft).to include("array :line_items do")
      expect(draft).to include("  optional :sku, :string # TODO: confirm the type")
      expect(draft).not_to include("if this is an array of hashes")
    end

    it "produces a draft that loads as a real contract" do
      source = "params.expect(user: [:name, address: [:city], line_items: [[:sku]]])"
      klass = permittable_class { class_eval(Permittable::Generator.draft(scan: Permittable::Generator.scan(source))) }
      params = { user: { name: "Jo", address: { city: "Hanoi" }, line_items: [{ sku: "A-1" }] } }
      result = controller(klass, params: params).permitted_params
      expect(result["name"]).to eq("Jo")
      expect(result["address"].to_h).to eq("city" => "Hanoi")
      expect(result["line_items"].first.to_h).to eq("sku" => "A-1")
    end
  end

  describe ".scan and things that are not code" do
    it "does not read a commented-out permit call" do
      scan = described_class.scan(<<~RUBY)
        def create
          # Legacy, kept for reference:
          # params.require(:admin).permit(:superuser, :impersonate_id)
          params.require(:user).permit(:name)
        end
      RUBY
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name])
      expect(scan.calls).to eq(1)
    end

    it "does not read a trailing comment on a live line" do
      scan = described_class.scan('params.permit(:name) # was params.permit(:admin)')
      expect(scan.scalars).to eq(%i[name])
      expect(scan.calls).to eq(1)
    end

    it "does not read a permit call inside an =begin/=end block" do
      scan = described_class.scan(<<~RUBY)
        =begin
        params.require(:old).permit(:legacy)
        =end
        params.permit(:name)
      RUBY
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[name])
    end

    it "keeps a `#` that is part of a string or interpolation, not a comment" do
      scan = described_class.scan(<<~RUBY)
        LABEL = "tracking #1"
        def create = params.require(:user).permit(:name)
      RUBY
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name])
    end

    it "still reads quoted permit keys, which live in string tokens" do
      scan = described_class.scan(%(params.permit("name", 'email', :age)))
      expect(scan.scalars).to eq(%i[name email age])
    end

    it "falls back to the raw source when the file cannot be lexed" do
      scan = described_class.scan("def broken( ; params.permit(:name)")
      expect(scan.scalars).to eq(%i[name])
    end

    it "does not read a permit call spelled out inside a string literal" do
      scan = described_class.scan(<<~RUBY)
        def create
          logger.warn "legacy path hit: params.require(:admin).permit(:superuser)"
        end
      RUBY
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq([])
      expect(scan.calls).to eq(0)
    end
  end

  describe ".draft from a model's columns" do
    before do
      ActiveRecord::Schema.define do
        create_table :gen_articles do |t|
          t.string   :title, null: false
          t.text     :body
          t.integer  :views
          t.float    :rating
          t.decimal  :price
          t.boolean  :published
          t.date     :published_on
          t.datetime :locked_at
          t.string   :status, null: false, default: "draft"
          t.json     :settings
          t.binary   :thumbnail
          t.timestamps
        end
      end
      stub_const("GenArticle", Class.new(TestModel) { self.table_name = "gen_articles" })
    end

    after { ActiveRecord::Base.connection.drop_table(:gen_articles, if_exists: true) }

    let(:draft) { described_class.draft(model: GenArticle) }

    it "wraps the fields in monitor-mode permit_params calls with root and model" do
      expect(draft).to include("permit_params :create, root: :gen_article, model: GenArticle, enforce: true, mode: :monitor do")
      expect(draft).to include("permit_params :update, root: :gen_article, model: GenArticle, enforce: true, mode: :monitor do")
      expect(draft).to end_with("end\n")
    end

    # Changing `mode: :monitor` to `mode: :enforce` is the whole flip, under
    # any app-wide mode. Without `enforce: true` the rule would be lazy: a
    # legacy action that never reads permitted_params validated nothing, while
    # the audit called it enforced.
    it "carries enforce: true, so the flipped draft validates before a legacy action" do
      flipped = draft[/permit_params :create.*?^end/m].sub("mode: :monitor", "mode: :enforce")
      expect(flipped).to include("enforce: true, mode: :enforce do")
      legacy = IntegrationHarness.build_controller do
        include Permittable

        class_eval(flipped)
        def create = render(json: params.require(:gen_article).permit(:title, :views).to_h)
      end
      bad = IntegrationHarness.dispatch(legacy, :create, method: "POST", json: { gen_article: { title: "t", views: "x" } })
      missing = IntegrationHarness.dispatch(legacy, :create, method: "POST", json: { gen_article: { views: 1 } })
      expect([bad.status, missing.status]).to eq([422, 422])
    end

    it "enforces after the flip even when the app runs Permittable.mode = :monitor" do
      flipped = draft[/permit_params :create.*?^end/m].sub("mode: :monitor", "mode: :enforce")
      legacy = IntegrationHarness.build_controller do
        include Permittable

        class_eval(flipped)
        def create = render(json: params.require(:gen_article).permit(:title, :views).to_h)
      end
      Permittable.mode = :monitor
      reply = IntegrationHarness.dispatch(legacy, :create, method: "POST", json: { gen_article: { title: "t", views: "x" } })
      expect(reply.status).to eq(422)
    ensure
      Permittable.mode = :enforce
    end

    it "behaves as a monitor rule until the flip: a bad request still reaches the action" do
      drafted = draft[/permit_params :create.*?^end/m]
      monitor = IntegrationHarness.build_controller do
        include Permittable

        class_eval(drafted)
        def create = render(json: params.require(:gen_article).permit(:title, :views).to_h)
      end
      reply = IntegrationHarness.dispatch(monitor, :create, method: "POST", json: { gen_article: { views: "x" } })
      expect(reply.status).to eq(200)
    end

    it "maps every column type onto the matching contract type" do
      expect(draft).to include("required :title, :string")
      expect(draft).to include("optional :body, :string")
      expect(draft).to include("optional :views, :integer")
      expect(draft).to include("optional :rating, :float")
      expect(draft).to include("optional :price, :decimal")
      expect(draft).to include("optional :published, :boolean")
      expect(draft).to include("optional :published_on, :date")
      expect(draft).to include("optional :locked_at, :datetime")
    end

    it "marks NOT NULL columns without a database default as required" do
      expect(draft).to include("required :title, :string")
      expect(draft).to match(/optional :status, :string\s+# database default: "draft"/)
    end

    it "skips the primary key and timestamps" do
      expect(draft).not_to include(":id")
      expect(draft).not_to include("created_at")
      expect(draft).not_to include("updated_at")
    end

    # An auto-increment column is assigned wherever it sits in the key: MySQL
    # allows `PRIMARY KEY (region, id)` with `id AUTO_INCREMENT`, and the
    # adapter says so through `auto_increment?`. sqlite cannot declare that
    # table (and older Rails' columns have no such flag), so the key is forced
    # onto gen_articles and its `id` column answers as MySQL's would; the
    # other part is the NOT NULL `title`.
    context "when an auto-increment column is part of a composite primary key (Rails 7.1+ returns an Array)" do
      before do
        mysql_like = Class.new(SimpleDelegator) do
          def auto_increment? = name == "id"
          def respond_to_missing?(name, include_private = false) = name == :auto_increment? || super
        end
        composite = Class.new(TestModel) do
          self.table_name = "gen_articles"

          def self.primary_key
            %w[id title]
          end
        end
        composite.define_singleton_method(:columns) { super().map { |column| mysql_like.new(column) } }
        stub_const("GenCompositeArticle", composite)
      end

      def create_rule(draft) = draft[/permit_params :create.*?^end/m]

      it "leaves the auto-increment part out of the columns-only draft and requires the other part" do
        draft = described_class.draft(model: GenCompositeArticle)
        expect(draft).not_to include(":id")
        expect(create_rule(draft)).to include("required :title, :string")
      end

      it "drafts the auto-increment part optional, never required, when the permit call lists it" do
        scan = described_class.scan("params.require(:gen_composite_article).permit(:id, :title)")
        draft = described_class.draft(model: GenCompositeArticle, scan: scan)
        expect(create_rule(draft)).to include("optional :id, :integer", "required :title, :string")
        expect(draft).not_to include("required :id")
      end
    end

    # An adapter whose columns do not answer `auto_increment?` falls back to
    # the integer of a single-column key.
    it "falls back to the integer of a single-column key when the column has no auto_increment? flag" do
      flagless = Class.new(SimpleDelegator) do
        def respond_to_missing?(name, include_private = false) = name != :auto_increment? && super
      end
      model = Class.new(TestModel) { self.table_name = "gen_articles" }
      model.define_singleton_method(:columns) { super().map { |column| flagless.new(column) } }
      stub_const("GenFlaglessArticle", model)
      expect(described_class.draft(model: GenFlaglessArticle)).not_to include(":id")
    end

    # The skip list is for columns drafted with nothing to say they are
    # client input. A permit call that names one says so, and the column
    # is as real as any other: typed from the schema, so the drift guard
    # stays on.
    context "when the permit call lists a primary key or a timestamp" do
      let(:scan) { described_class.scan("params.require(:gen_article).permit(:id, :title, :created_at, :updated_at)") }
      let(:draft) { described_class.draft(model: GenArticle, scan: scan) }

      it "drafts them with their real types, not as virtual string fields" do
        expect(draft).to include("optional :id, :integer")
        expect(draft).to include("optional :created_at, :datetime")
        expect(draft).to include("optional :updated_at, :datetime")
        expect(draft).not_to include("virtual")
        expect(draft).not_to include("not a database column")
      end

      it "drafts them optional although the columns are NOT NULL, since the database or Rails assigns them" do
        expect(draft).to include("required :title, :string")
        expect(draft.scan(/^\s*required :\w+/)).to eq(["  required :title"])
      end

      it "loads, and casts a timestamp a client sends as the column's type" do
        enforced = draft.gsub("mode: :monitor", "mode: :enforce")
        klass = permittable_class { class_eval(enforced) }
        params = { gen_article: { title: "Hi", created_at: "2026-10-17T12:00:00Z" } }
        permitted = controller(klass, params: params).permitted_params
        expect(permitted["created_at"]).to respond_to(:year)
      end

      it "types every column of a composite primary key from the schema" do
        composite = Class.new(TestModel) do
          self.table_name = "gen_articles"

          def self.primary_key
            %w[id views]
          end
        end
        stub_const("GenCompositeArticle", composite)
        scan = described_class.scan("params.require(:gen_article).permit(:views, :title)")
        draft = described_class.draft(model: GenCompositeArticle, scan: scan)
        expect(draft).to include("optional :views, :integer")
        expect(draft).not_to include("virtual")
      end
    end

    # Only a key the database generates is assigned: a client has to send a
    # natural key, and the column is NOT NULL with no default to say so.
    context "when a primary key is the client's to send" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_items, primary_key: :sku, id: :string do |t|
            t.string :title, null: false
          end
          create_table :gen_order_lines, primary_key: %i[order_id pos] do |t|
            t.integer :order_id, null: false
            t.integer :pos, null: false
            t.string :note
          end
          create_table :gen_tokens, id: :string, default: -> { "(lower(hex(randomblob(16))))" } do |t|
            t.string :label
          end
        end
        stub_const("GenItem", Class.new(TestModel) { self.table_name = "gen_items" })
        stub_const("GenOrderLine", Class.new(TestModel) { self.table_name = "gen_order_lines" })
        stub_const("GenToken", Class.new(TestModel) { self.table_name = "gen_tokens" })
      end

      after do
        %i[gen_items gen_order_lines gen_tokens].each { |table| ActiveRecord::Base.connection.drop_table(table, if_exists: true) }
      end

      def create_rule(draft) = draft[/permit_params :create.*?^end/m]

      it "drafts a natural string key the permit call lists as required on create" do
        scan = described_class.scan("params.require(:gen_item).permit(:sku, :title)")
        draft = described_class.draft(model: GenItem, scan: scan)
        expect(create_rule(draft)).to include("required :sku, :string")
        expect(draft[/permit_params :update.*?^end/m]).to include("optional :sku, :string")
      end

      it "drafts a natural string key as required when drafting from the columns alone" do
        expect(create_rule(described_class.draft(model: GenItem))).to include("required :sku, :string")
      end

      it "drafts the parts of a composite key as required on create, not left out or optional" do
        columns_only = described_class.draft(model: GenOrderLine)
        expect(create_rule(columns_only)).to include("required :order_id, :integer", "required :pos, :integer")

        scan = described_class.scan("params.require(:gen_order_line).permit(:order_id, :pos, :note)")
        permitted = described_class.draft(model: GenOrderLine, scan: scan)
        expect(create_rule(permitted)).to include("required :order_id, :integer", "required :pos, :integer")
      end

      it "still treats a key the database fills in (a default function) as assigned" do
        expect(described_class.draft(model: GenToken)).not_to include(":id")

        scan = described_class.scan("params.require(:gen_token).permit(:id, :label)")
        draft = described_class.draft(model: GenToken, scan: scan)
        expect(draft).to include("optional :id, :string")
        expect(draft).not_to include("required")
      end
    end

    it "still leaves the primary key and timestamps out when a scan names no field and the columns are drafted" do
      scan = described_class.scan("params.require(:gen_article).permit(*PERMITTED)")
      draft = described_class.draft(model: GenArticle, scan: scan)
      expect(draft).to include("required :title, :string")
      expect(draft).not_to match(/:(id|created_at|updated_at)\b/)
    end

    it "maps a json column onto the opaque :json contract type" do
      expect(draft).to include("optional :settings, :json")
    end

    # :json accepts only an object. A json/jsonb column whose default is an
    # array stores arrays, so drafting it as :json rejected, once enforced,
    # exactly what every client sends for it.
    it "leaves a TODO, not a hash-only :json field, for a json column whose default is an array" do
      ActiveRecord::Schema.define do
        create_table(:gen_documents) do |t|
          t.json :labels, null: false, default: []
          t.json :settings, default: {}
        end
      end
      stub_const("GenDocument", Class.new(TestModel) { self.table_name = "gen_documents" })
      draft = described_class.draft(model: GenDocument)
      expect(draft).to match(/# TODO: labels \(json\) defaults to an array, which :json refuses/)
      expect(draft).to include("array :labels")
      expect(draft).not_to match(/optional :labels, :json/)
      expect(draft).to match(/optional :settings, :json # database default: "\{\}"/)
    ensure
      ActiveRecord::Base.connection.drop_table(:gen_documents, if_exists: true)
    end

    it "hints at what the contract cannot say for decimal, routing-key and json columns" do
      ActiveRecord::Schema.define do
        create_table(:gen_hints) do |t|
          t.decimal :price, precision: 8, scale: 2
          t.string :format
          t.json :settings
        end
      end
      stub_const("GenHint", Class.new(TestModel) { self.table_name = "gen_hints" })
      draft = described_class.draft(model: GenHint)
      expect(draft).to match(/:price, :decimal # .*TODO: decimal\(8,2\): the contract does not bound precision/)
      expect(draft).to match(/:format, :string # TODO: format is also a Rails request key/)
      expect(draft).to match(/:settings, :json # TODO: settings \(json\): a :json field accepts an object only/)
    ensure
      ActiveRecord::Base.connection.drop_table(:gen_hints, if_exists: true)
    end

    it "leaves a TODO comment for columns with no contract type at all" do
      expect(draft).to match(/# TODO: thumbnail \(binary\) has no contract type/)
    end

    # A client sends a time as text ("07:30"), so a nested block or an array
    # would refuse every request the legacy permit accepted.
    it "advises a text field, not a nested block or an array, for a scalar column with no contract type" do
      ActiveRecord::Schema.define do
        create_table(:gen_shifts) do |t|
          t.string :name
          t.time :wake_at
        end
      end
      stub_const("GenShift", Class.new(TestModel) { self.table_name = "gen_shifts" })
      draft = described_class.draft(model: GenShift, scan: described_class.scan("params.require(:gen_shift).permit(:name, :wake_at)"))
      expect(draft).to match(/# TODO: wake_at \(time\) has no contract type — declare it by hand.*`:string` with a `format:`/)
      expect(draft).not_to include("nested block")
    ensure
      ActiveRecord::Base.connection.drop_table(:gen_shifts, if_exists: true)
    end

    it "drafts a TODO when the legacy fetch default accepted a request without the root" do
      draft = described_class.draft(model: GenArticle, scan: described_class.scan("params.fetch(:gen_article, {}).permit(:title)"))
      expect(draft).to include("# TODO: legacy accepted a request without `gen_article`")
    end

    it "drafts the columns with a TODO when the only permit call could not be read" do
      scan = described_class.scan("params.require(:gen_article).permit(*policy(@a).keys)")
      draft = described_class.draft(model: GenArticle, scan: scan)
      expect(draft).to include("root: :gen_article").and include("optional :title")
      expect(draft).to include("# TODO: could not read this params call; declare its fields by hand: " \
                               "params.require(:gen_article).permit(*policy(@a).keys)")
    end

    it "words the missing-root TODO for the spelling that answered the request" do
      draft = described_class.draft(model: GenArticle, scan: described_class.scan("params[:gen_article]&.permit(:title)"))
      expect(draft).to include("# TODO: legacy accepted a request without `gen_article` (a `fetch` default or `&.permit` answered it)")
    end

    it "drafts a TODO, with the columns, for permit!, which names no fields" do
      draft = described_class.draft(model: GenArticle, scan: described_class.scan("params.require(:gen_article).permit!"))
      expect(draft).to include("root: :gen_article").and include("# TODO: could not parse from the permit call: permit!")
    end

    it "produces a draft that loads as a real contract and validates a request" do
      klass = permittable_class { class_eval(Permittable::Generator.draft(model: GenArticle)) }
      expect(klass.permit_rule_for("create")).not_to be_nil

      params = { gen_article: { title: "Hello", views: "3" } }
      expect(controller(klass, params: params).permitted_params).to eq("title" => "Hello", "views" => 3)
    end
  end

  describe ".draft of nested attributes for a has_many" do
    before do
      ActiveRecord::Schema.define do
        create_table(:gen_people) { |t| t.string :name }
        create_table(:gen_addresses) do |t|
          t.references :gen_person
          t.string :city
        end
        create_table(:gen_profiles) do |t|
          t.references :gen_person
          t.string :bio
        end
      end
      stub_const("GenAddress", Class.new(TestModel) { self.table_name = "gen_addresses" })
      stub_const("GenProfile", Class.new(TestModel) { self.table_name = "gen_profiles" })
      stub_const("GenPerson", Class.new(TestModel) do
        self.table_name = "gen_people"
        has_many :addresses, class_name: "GenAddress", foreign_key: :gen_person_id
        has_one :profile, class_name: "GenProfile", foreign_key: :gen_person_id
        accepts_nested_attributes_for :addresses, :profile
      end)
    end

    after { %i[gen_people gen_addresses gen_profiles].each { |t| ActiveRecord::Base.connection.drop_table(t, if_exists: true) } }

    let(:scan) do
      described_class.scan("params.require(:gen_person).permit(:name, addresses_attributes: [:city], profile_attributes: [:bio])")
    end

    # fields_for sends a has_many's records as an index-keyed Hash, which a
    # nested block read as unknown keys and silently dropped.
    it "drafts a collection's nested attributes as an array, and a has_one's as a nested block" do
      draft = described_class.draft(model: GenPerson, scan: scan)
      expect(draft).to match(/^ +array :addresses_attributes do$/)
      expect(draft).to match(/optional :profile_attributes do # TODO/)
    end

    it "produces a draft that keeps every record fields_for sends" do
      source = described_class.draft(model: GenPerson, scan: scan)
      klass = permittable_class { class_eval(source) }
      sent = { gen_person: { name: "Jo", addresses_attributes: { "0" => { city: "Paris" }, "1" => { city: "Rome" } } } }
      expect(controller(klass, params: sent).permittable_violations).to eq([])
      expect(controller(klass, params: sent).permitted_params[:addresses_attributes])
        .to eq([{ "city" => "Paris" }, { "city" => "Rome" }])
    end
  end

  describe ".draft from a model with array columns" do
    # sqlite has no array columns, so the model is a duck shaped like a
    # PostgreSQL model: Rails reports `t.string :tags, array: true` as
    # type :string with array? true.
    let(:column_class) do
      Struct.new(:name, :type, :null, :default, :default_function, :array, :sql_type, keyword_init: true) do
        def array? = array
      end
    end

    let(:columns) do
      [column_class.new(name: "id", type: :integer, null: false, array: false),
       column_class.new(name: "title", type: :string, null: true, array: false),
       column_class.new(name: "tags", type: :string, null: true, default: "{}", array: true, sql_type: "character varying[]"),
       column_class.new(name: "scores", type: :integer, null: false, array: true, sql_type: "integer[]"),
       column_class.new(name: "labels", type: :jsonb, null: true, array: true, sql_type: "jsonb[]")]
    end

    let(:model) do
      cols = columns
      Class.new do
        define_singleton_method(:name) { "Post" }
        define_singleton_method(:columns) { cols }
        define_singleton_method(:column_names) { cols.map(&:name) }
        define_singleton_method(:columns_hash) { cols.to_h { |c| [c.name, c] } }
        define_singleton_method(:table_exists?) { true }
        define_singleton_method(:table_name) { "posts" }
        define_singleton_method(:primary_key) { "id" }
      end
    end

    let(:draft) { described_class.draft(model: model) }

    it "drafts an array column as an array field of the column's type, never as a scalar" do
      expect(draft).to match(/optional :title, :string$/)
      expect(draft).to match(/array :tags, of: :string # database default: "\{\}"/)
      expect(draft).to match(/array :scores, of: :integer, required: true/)
      expect(draft).not_to match(/optional :tags, :string/)
    end

    it "leaves a TODO for an array column whose element type has no scalar contract type" do
      expect(draft).to match(/# TODO: labels \(jsonb\[\]\) has no contract type — declare it as an `array ... do` block/)
    end

    it "produces a draft that accepts the array the column stores" do
      stub_const("Post", model)
      source = draft.gsub("mode: :monitor", "mode: :enforce")
      klass = permittable_class { class_eval(source) }
      params = { post: { title: "x", tags: %w[a b], scores: %w[1 2] } }
      expect(controller(klass, params: params).permitted_params).to eq("title" => "x", "tags" => %w[a b], "scores" => [1, 2])
    end
  end

  describe ".draft of a contract the model would actually accept" do
    after do
      %i[gen_blog_posts gen_orders gen_shipments gen_vehicles gen_fleet_cars gen_oddities gen_typed_things].each do |table|
        ActiveRecord::Base.connection.drop_table(table, if_exists: true)
      end
    end

    def load_draft(draft)
      permittable_class { class_eval(draft) }
    end

    def violations(klass, params, action:)
      controller(klass, params: params, action: action).permittable_violations
    end

    # The schema's own spelling of lock_version's `default: 0`, which the
    # draft echoes: "0" from the sqlite adapter through Rails 8.0, 0 in 8.1.
    def lock_default
      ActiveRecord::Base.connection.columns(:gen_vehicles).find { |c| c.name == "lock_version" }.default.inspect
    end

    # The model casts a value through its attribute type, which the attribute
    # API can set apart from the column's: drafted from the column alone, the
    # contract rejected what the model accepts.
    context "with the attribute API over a column of another type" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_typed_things, force: true do |t|
            t.text :prefs
            t.text :settings
            t.string :amount
            t.integer :flag
          end
        end
        stub_const("GenTypedThing", Class.new(TestModel) do
          self.table_name = "gen_typed_things"
          attribute :prefs, :json
          attribute :amount, :decimal
          attribute :flag, :boolean
          store :settings, accessors: [:theme], coder: JSON
        end)
      end

      it "drafts the attribute's type, and a draft that accepts what the model does" do
        draft = described_class.draft(model: GenTypedThing)
        expect(draft).to include("optional :prefs, :json", "optional :amount, :decimal", "optional :flag, :boolean")

        klass = load_draft(draft)
        params = { gen_typed_thing: { prefs: { "a" => 1 }, amount: "1.5", flag: "true" } }
        expect(violations(klass, params, action: "create")).to eq([])
      end

      it "drafts what loads under check_column_types, which compares the attribute's type" do
        Permittable.check_column_types = true
        expect { load_draft(described_class.draft(model: GenTypedThing)) }.not_to raise_error
      ensure
        Permittable.check_column_types = false
      end

      it "leaves a serialized column as a TODO rather than a type" do
        draft = described_class.draft(model: GenTypedThing)
        expect(draft).to match(/^\s*# TODO: settings \(serialized\)/)
        expect(draft).not_to match(/optional :settings/)
      end
    end

    context "with a namespaced model" do
      before do
        ActiveRecord::Schema.define do
          create_table(:gen_blog_posts) { |t| t.string :title }
        end
        stub_const("Blog::Post", Class.new(TestModel) { self.table_name = "gen_blog_posts" })
      end

      it "roots the draft at model_name.param_key, which is what Rails forms submit" do
        draft = described_class.draft(model: Blog::Post)
        expect(draft).to include("root: :blog_post, model: Blog::Post")
        expect(violations(load_draft(draft), { blog_post: { title: "Hi" } }, action: "create")).to eq([])
      end

      it "keeps a single :create, :update rule when no column is required" do
        draft = described_class.draft(model: Blog::Post)
        expect(draft.scan("permit_params").length).to eq(1)
        expect(draft).to include("permit_params :create, :update, root: :blog_post")
      end
    end

    context "with NOT NULL columns and a partial update" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_blog_posts do |t|
            t.string :title, null: false
            t.text   :body
          end
        end
        stub_const("GenBlogPost", Class.new(TestModel) { self.table_name = "gen_blog_posts" })
      end

      let(:draft) { described_class.draft(model: GenBlogPost) }

      it "drafts a :create rule that requires them and an :update rule that does not" do
        create, update = draft.split("permit_params").drop(1)
        expect(create).to start_with(" :create, ")
        expect(create).to include("required :title, :string")
        expect(update).to start_with(" :update, ")
        expect(update).to include("optional :title, :string")
        expect(update).not_to include("required")
      end

      it "lets a PATCH carrying only the edited field through, while create still insists" do
        klass = load_draft(draft)
        expect(violations(klass, { gen_blog_post: { body: "Edited" } }, action: "update")).to eq([])
        expect(violations(klass, { gen_blog_post: { body: "New" } }, action: "create"))
          .to eq([{ param: "gen_blog_post.title", code: "missing" }])
      end

      it "splits a scanned draft too, since its required fields come from the same columns" do
        scan = described_class.scan("params.require(:gen_blog_post).permit(:title, :body)")
        draft = described_class.draft(model: GenBlogPost, scan: scan)
        expect(draft).to include("permit_params :create, ")
        expect(draft).to include("permit_params :update, ")
        expect(violations(load_draft(draft), { gen_blog_post: { body: "Edited" } }, action: "update")).to eq([])
      end
    end

    context "with a Rails enum" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_orders do |t|
            t.integer :status, null: false, default: 0
            t.string  :kind
          end
        end
        stub_const("GenOrder", Class.new(TestModel) do
          self.table_name = "gen_orders"
          if ActiveRecord.version >= Gem::Version.new("7.0")
            enum :status, { pending: 0, shipped: 1 }
            enum :kind, { retail: "retail", wholesale: "wholesale" }
          else
            enum status: { pending: 0, shipped: 1 }
            enum kind: { retail: "retail", wholesale: "wholesale" }
          end
        end)
      end

      let(:draft) { described_class.draft(model: GenOrder) }

      it "drafts the enum as the string keys a form sends, read from the model" do
        expect(draft).to include('optional :status, :string, in: GenOrder.statuses.keys # database default: "pending"')
      end

      it "accepts an enum key and rejects anything else" do
        klass = load_draft(draft)
        expect(violations(klass, { gen_order: { status: "shipped" } }, action: "update")).to eq([])
        expect(violations(klass, { gen_order: { status: "lost" } }, action: "update"))
          .to eq([{ param: "gen_order.status", code: "inclusion" }])
      end

      it "leaves a TODO for the stored integers, which Rails also assigns but :string passes on as text" do
        expect(draft).to match(
          /optional :status, .*; TODO: Rails also assigns the stored integers \(status: 1\).*GenOrder\.statuses\.values/
        )
      end

      # The TODO is advice to paste, so it has to survive the type guard and
      # keep names intact: the obvious `key(v.to_i) || v` read "shipped" as
      # 0 and handed the action "pending".
      it "spells out a stored-integer recipe that loads under check_column_types and keeps names intact" do
        expect(draft).to include("transform: ->(v) { GenOrder.statuses.key(Integer(v, exception: false)) || v }")
        Permittable.check_column_types = true
        klass = load_draft(<<~RUBY)
          permit_params :update, root: :gen_order, model: GenOrder do
            optional :status, :string, in: GenOrder.statuses.keys + GenOrder.statuses.values.map(&:to_s),
                                       transform: ->(v) { GenOrder.statuses.key(Integer(v, exception: false)) || v }
          end
        RUBY
        %w[1 shipped].each do |sent|
          expect(controller(klass, params: { gen_order: { status: sent } }, action: "update").permitted_params)
            .to eq("status" => "shipped"), "for #{sent}"
        end
      ensure
        Permittable.check_column_types = false
      end

      it "leaves no stored-integer TODO on an enum whose stored values are strings" do
        expect(draft.lines.grep(/:kind\b/)).to eq(["  optional :kind, :string, in: GenOrder.kinds.keys\n"])
      end

      it "reaches an enum whose accessor is not a method name through defined_enums, so the draft loads" do
        ActiveRecord::Schema.define do
          create_table(:gen_oddities) { |t| t.integer "first-status" }
        end
        stub_const("GenOddEnum", Class.new(TestModel) do
          self.table_name = "gen_oddities"
          if ActiveRecord.version >= Gem::Version.new("7.0")
            enum :'first-status', { open: 0, closed: 1 }, prefix: true
          else
            enum "first-status" => { open: 0, closed: 1 }, _prefix: true
          end
        end)
        draft = described_class.draft(model: GenOddEnum)
        expect(draft).to include('optional :"first-status", :string, in: GenOddEnum.defined_enums["first-status"].keys')
        expect(draft).to include('add GenOddEnum.defined_enums["first-status"].values.map(&:to_s) to in:')

        klass = load_draft(draft)
        expect(violations(klass, { gen_odd_enum: { "first-status" => "closed" } }, action: "update")).to eq([])
        expect(violations(klass, { gen_odd_enum: { "first-status" => "ajar" } }, action: "update"))
          .to eq([{ param: "gen_odd_enum.first-status", code: "inclusion" }])
      end

      it "reaches an enum whose pluralized accessor the model does not answer to, so the draft loads" do
        stub_const("GenOrderNoReader", Class.new(TestModel) do
          self.table_name = "gen_orders"
          if ActiveRecord.version >= Gem::Version.new("7.0")
            enum :status, { pending: 0, shipped: 1 }
          else
            enum status: { pending: 0, shipped: 1 }
          end
          # Simulate an accessor renamed or excluded out from under the enum:
          # "statuses" matches the identifier regex, but the model no longer
          # responds to it.
          singleton_class.send(:undef_method, :statuses)
        end)

        draft = described_class.draft(model: GenOrderNoReader)
        expect(draft).to include('optional :status, :string, in: GenOrderNoReader.defined_enums["status"].keys')

        klass = load_draft(draft)
        expect(violations(klass, { gen_order_no_reader: { status: "shipped" } }, action: "update")).to eq([])
        expect(violations(klass, { gen_order_no_reader: { status: "lost" } }, action: "update"))
          .to eq([{ param: "gen_order_no_reader.status", code: "inclusion" }])
      end
    end

    context "with defaults the model declares rather than the database" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_shipments do |t|
            t.integer :status, null: false
            t.string  :carrier, null: false
            t.string  :token, null: false
            t.json    :prefs
            t.decimal :fee
            t.float   :weight
            t.datetime :ships_at
          end
        end
        # A type whose cast is app code that must not run while drafting —
        # the note is written from the default as declared, never cast.
        loud = Class.new(ActiveModel::Type::String) do
          def cast(_value) = raise("a type cast ran while drafting")
          def deserialize(_value) = raise("a type deserialize ran while drafting")
        end
        stub_const("GenShipment", Class.new(TestModel) do
          self.table_name = "gen_shipments"
          if ActiveRecord.version >= Gem::Version.new("7.0")
            enum :status, { pending: 0, shipped: 1 }, default: :pending
          else
            enum status: { pending: 0, shipped: 1 }, _default: "pending"
          end
          attribute :carrier, loud.new, default: "post"
          attribute :prefs, :json, default: {}
          attribute :fee, :decimal, default: BigDecimal("1.5")
          attribute :weight, :float, default: 2.5
          attribute :ships_at, :datetime, default: Time.utc(2026, 1, 1)
          # Calling this would be a side effect of drafting (and its value
          # today says nothing about tomorrow's), so the draft must not.
          attribute :token, :string, default: -> { raise "a Proc default was called while drafting" }
        end)
      end

      let(:draft) { described_class.draft(model: GenShipment) }

      it "does not require a NOT NULL column the model fills in, and shows an enum's default as its key" do
        expect(draft).to include('optional :status, :string, in: GenShipment.statuses.keys # model default: "pending"')
        expect(draft).to include('optional :carrier, :string # model default: "post"')
        expect(draft).to include("optional :token, :string # model default: computed by a Proc")
        expect(draft).not_to include("required")
      end

      it "writes each default as declared, without casting it, in a readable form" do
        expect(draft).to include("optional :prefs, :json # model default: {}")
        expect(draft).to include("optional :fee, :decimal # model default: 1.5\n")
        expect(draft).to include("optional :weight, :float # model default: 2.5\n")
        expect(draft).to include("optional :ships_at, :datetime # model default: 2026-01-01 00:00:00 UTC\n")
      end

      it "keeps one rule, which loads and accepts a create that omits them" do
        expect(draft.scan("permit_params").length).to eq(1)
        expect(violations(load_draft(draft), { gen_shipment: { carrier: "ups" } }, action: "create")).to eq([])
      end
    end

    context "when the model raises while it is being read" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_vehicles do |t|
            t.string  :type
            t.string  :name, null: false
            t.string  :colour
            t.integer :lock_version, null: false, default: 0
          end
        end
        stub_const("GenBrokenVehicle", Class.new(TestModel) { self.table_name = "gen_vehicles" })
        # Break reading two columns' defaults — an ordinary one and the
        # locking column — after the schema has loaded, so the error comes
        # from the introspection on top of it.
        #
        # Rails main freezes the model's attribute set, and rspec-mocks
        # cannot proxy a frozen object, so the set is frozen here on every
        # Rails line and the failure comes from a delegating stand-in that
        # the model hands out in its place.
        defaults = GenBrokenVehicle._default_attributes.freeze
        broken = SimpleDelegator.new(defaults)
        broken_names = %w[name lock_version]
        broken.define_singleton_method(:[]) do |name|
          raise ArgumentError, "misconfigured\nsecond line" if broken_names.include?(name)

          defaults[name]
        end
        allow(GenBrokenVehicle).to receive(:_default_attributes).and_return(broken)
      end

      let(:draft) { described_class.draft(model: GenBrokenVehicle) }

      it "degrades only the column it could not read, and says so in a TODO" do
        expect(draft).to include(
          "required :name, :string # TODO: could not read what the model adds to name " \
          "(ArgumentError: misconfigured second line) — check its enum and default by hand\n"
        )
        expect(draft).to include("optional :colour, :string\n")
        expect(load_draft(draft).permit_rule_for("update")[:fields].map { |f| f[:name] }).to eq(%i[name colour])
      end

      it "still keeps the STI and locking columns out of the fields" do
        expect(draft).not_to match(/^\s*(required|optional) :(type|lock_version)\b/)
        expect(draft).to include("# TODO: type is the STI inheritance column")
        expect(draft).to include("# TODO: lock_version is the optimistic-locking column")
      end

      it "still drafts nothing from the model when the schema itself cannot be read" do
        stub_const("GenUnreachable", Class.new(TestModel) { self.table_name = "gen_vehicles" })
        allow(GenUnreachable).to receive(:columns).and_raise(ActiveRecord::StatementInvalid, "no such table")
        expect(described_class.draft(model: GenUnreachable)).to be_nil
      end

      it "lets a real bug from schema access propagate instead of drafting an empty contract" do
        # Same rescue scope as ColumnGuard.schema_reachable?: only
        # ActiveRecord::ActiveRecordError is swallowed (a genuinely
        # unreachable schema). Anything else — a broken custom type
        # adapter, a real app bug — must surface loudly rather than
        # quietly falling back to "no columns".
        stub_const("GenMisconfigured", Class.new(TestModel) { self.table_name = "gen_vehicles" })
        allow(GenMisconfigured).to receive(:columns).and_raise(NoMethodError, "undefined method `type' for nil")
        expect { described_class.draft(model: GenMisconfigured) }
          .to raise_error(NoMethodError, /undefined method `type'/)
      end
    end

    context "with STI and optimistic locking" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_vehicles do |t|
            t.string  :type
            t.string  :name
            t.integer :lock_version, null: false, default: 0
          end
        end
        stub_const("GenVehicle", Class.new(TestModel) { self.table_name = "gen_vehicles" })
      end

      let(:draft) { described_class.draft(model: GenVehicle) }

      it "does not draft the inheritance or locking column as a client-writable field" do
        expect(draft).not_to match(/^\s*(required|optional) :type\b/)
        expect(draft).not_to match(/^\s*(required|optional) :lock_version\b/)
        expect(draft).to include("optional :name, :string")
      end

      it "names each omitted column in a TODO saying why" do
        expect(draft).to match(/# TODO: type is the STI inheritance column — .*changes the record's class/)
        expect(draft).to match(/# TODO: lock_version is the optimistic-locking column — /)
      end

      it "leaves a plain `type` column alone when the model has turned STI off" do
        stub_const("GenPlainVehicle", Class.new(TestModel) do
          self.table_name = "gen_vehicles"
          self.inheritance_column = nil
        end)
        expect(described_class.draft(model: GenPlainVehicle)).to include("optional :type, :string")
      end

      it "loads" do
        expect(load_draft(draft).permit_rule_for("update")[:fields].map { |f| f[:name] }).to eq(%i[name])
      end

      it "says to declare lock_version here when the draft is one :create, :update rule" do
        expect(draft.scan("permit_params").length).to eq(1)
        expect(draft).to include("declare `optional :lock_version, :integer` here")
        expect(draft).not_to include(":update rule")
      end

      it "points the :create rule at the :update rule when the draft splits" do
        ActiveRecord::Schema.define do
          create_table :gen_fleet_cars do |t|
            t.string  :vin, null: false
            t.integer :lock_version, null: false, default: 0
          end
        end
        stub_const("GenFleetCar", Class.new(TestModel) { self.table_name = "gen_fleet_cars" })
        create, update = described_class.draft(model: GenFleetCar).split("permit_params").drop(1)
        expect(create).to include("declare `optional :lock_version, :integer` in the :update rule below")
        expect(update).to include("declare `optional :lock_version, :integer` here")
      end

      it "keeps them as fields, with a TODO, when the controller's own permit call lists them" do
        scan = described_class.scan("params.require(:gen_vehicle).permit(:name, :type, :lock_version)")
        draft = described_class.draft(model: GenVehicle, scan: scan)
        expect(draft).to match(
          /^\s*optional :lock_version, :integer # database default: #{lock_default}; TODO: lock_version is the optimistic-locking/
        )
        expect(draft).to match(/^\s*optional :type, :string # TODO: type is the STI inheritance column — kept because/)

        klass = load_draft(draft)
        params = { gen_vehicle: { name: "Van", lock_version: "3" } }
        expect(violations(klass, params, action: "update")).to eq([])
        expect(controller(klass, params: params, action: "update").permitted_params)
          .to eq("name" => "Van", "lock_version" => 3)
      end

      it "treats lock_version as an ordinary column when the model has turned optimistic locking off" do
        stub_const("GenUnlockedVehicle", Class.new(TestModel) do
          self.table_name = "gen_vehicles"
          self.lock_optimistically = false
        end)
        draft = described_class.draft(model: GenUnlockedVehicle)
        expect(draft).to include("optional :lock_version, :integer # database default: #{lock_default}")
        expect(draft).not_to include("optimistic-locking")
      end
    end

    context "with no column a client should write" do
      after { ActiveRecord::Base.connection.drop_table(:gen_empties, if_exists: true) }

      def model_on(&columns)
        ActiveRecord::Schema.define { create_table(:gen_empties, &columns) }
        stub_const("GenEmpty", Class.new(TestModel) { self.table_name = "gen_empties" })
      end

      # A rule with no field raises `a contract must declare at least one
      # field` when pasted, so there is nothing loadable to draft: nil, which
      # the rake task already skips.
      it "drafts nothing for a model whose only columns are the STI and locking ones" do
        model_on do |t|
          t.string  :type
          t.integer :lock_version, null: false, default: 0
        end
        expect(described_class.draft(model: GenEmpty)).to be_nil
      end

      it "drafts nothing when the rest has no contract type" do
        model_on do |t|
          t.string :type
          t.binary :thumbnail
        end
        expect(described_class.draft(model: GenEmpty)).to be_nil
      end

      it "drafts nothing for a model with only a primary key and timestamps" do
        model_on(&:timestamps)
        expect(described_class.draft(model: GenEmpty)).to be_nil
        expect(described_class.for_controller(Class.new { def self.controller_name = "gen_empties" })).to be_nil
      end

      it "still drafts, and loads, once the permit call lists one of them" do
        model_on do |t|
          t.string  :type
          t.integer :lock_version, null: false, default: 0
        end
        scan = described_class.scan("params.require(:gen_empty).permit(:lock_version)")
        draft = described_class.draft(model: GenEmpty, scan: scan)
        expect(load_draft(draft).permit_rule_for("update")[:fields].map { |f| f[:name] }).to eq(%i[lock_version])
      end
    end

    context "with column names that are not symbol literals" do
      before do
        ActiveRecord::Schema.define do
          create_table :gen_oddities do |t|
            t.string  "first-name"
            t.boolean "2fa_enabled"
            t.string  "Email Address"
          end
        end
        stub_const("GenOddity", Class.new(TestModel) { self.table_name = "gen_oddities" })
      end

      it "quotes them, so the draft is valid Ruby that loads and reads them" do
        draft = described_class.draft(model: GenOddity)
        expect(draft).to include('optional :"first-name", :string')
        expect(draft).to include('optional :"2fa_enabled", :boolean')
        expect(draft).to include('optional :"Email Address", :string')
        params = { gen_oddity: { "first-name" => "Jo", "2fa_enabled" => "true", "Email Address" => "jo@x.io" } }
        expect(violations(load_draft(draft), params, action: "create")).to eq([])
      end
    end

    # A column name reaches the draft in comments too (a TODO note), outside any
    # quoted literal. A line break in it must not end that comment: the text
    # after it would be live Ruby for whoever pastes the draft. Only "\n" (and
    # "\r\n") ends a comment in Ruby's lexer; "\r" is collapsed as well since
    # editors and terminals show it as a break. The others never end one, and
    # the draft must stay valid with them too.
    context "with a line terminator in a column name" do
      marker = "INJECTED"
      terminators = { "LF" => "\n", "CRLF" => "\r\n", "CR" => "\r", "VT" => "\v", "FF" => "\f",
                      "NEL" => "\u0085", "LS" => " ", "PS" => " " }

      # Every token holding the marker is a comment or a quoted literal's text,
      # so nothing injected from a name is code.
      def injected_outside_comment(draft, marker)
        Ripper.lex(draft).select { |(_, type, text)| text.include?(marker) && %i[on_comment on_tstring_content].exclude?(type) }
      end

      terminators.each do |label, term|
        it "keeps a draft valid and the text inert for a #{label} (json, json array default, binary)" do
          json = "json_#{label}#{term}#{marker}('id') #"
          array = "array_#{label}#{term}#{marker}('id') #"
          blob = "blob_#{label}#{term}#{marker}('id') #"
          ActiveRecord::Schema.define do
            create_table :gen_injected do |t|
              t.json json
              t.json array, default: []
              t.binary blob
            end
          end
          stub_const("GenInjected", Class.new(TestModel) { self.table_name = "gen_injected" })
          draft = described_class.draft(model: GenInjected)

          expect(Ripper.sexp(draft)).not_to be_nil
          expect { RubyVM::InstructionSequence.compile(draft) }.not_to raise_error
          expect(draft).to include(json.to_sym.inspect, array.to_sym.inspect)
          expect(draft.scan(marker).size).to be >= 5
          expect(injected_outside_comment(draft, marker)).to eq([])
          expect(draft.delete("\n")).not_to include("\r") # Symbol#inspect escapes it inside the literal
          expect(load_draft(draft).permit_rule_for("create")[:fields].map { |f| f[:name] }).to eq([json.to_sym])
        ensure
          ActiveRecord::Base.connection.drop_table(:gen_injected, if_exists: true)
        end
      end
    end
  end

  describe ".draft from a scan plus a model" do
    before do
      ActiveRecord::Schema.define do
        create_table :gen_users do |t|
          t.string  :name, null: false
          t.integer :age
          t.string  :unrelated_column
        end
      end
      stub_const("GenUser", Class.new(TestModel) { self.table_name = "gen_users" })
    end

    after { ActiveRecord::Base.connection.drop_table(:gen_users, if_exists: true) }

    let(:scan) do
      described_class.scan(
        "params.require(:account).permit(:name, :age, :password_confirmation, tag_names: [], address: [:city])"
      )
    end
    let(:draft) { described_class.draft(model: GenUser, scan: scan) }

    it "includes only the scanned keys, typed from their columns" do
      expect(draft).to include("required :name, :string")
      expect(draft).to include("optional :age, :integer")
      expect(draft).not_to include("unrelated_column")
    end

    it "prefers the scanned root over the model-derived one" do
      expect(draft).to include("root: :account")
    end

    it "marks scanned keys that are not columns as virtual with a TODO" do
      expect(draft).to match(/optional :password_confirmation, :string, virtual: true\s+# TODO: not a database column/)
    end

    it "drafts array and nested keys with confirmation TODOs" do
      expect(draft).to match(/array :tag_names, of: :string\s+# TODO: confirm the element type, and declare length:/)
      expect(draft).to match(/optional :address do\s+# TODO: .*array :address do/)
      expect(draft).to match(/optional :city, :string\s+# TODO: confirm the type/)
    end

    it "surfaces unparsed permit arguments as a TODO instead of dropping them" do
      unparsed = described_class.scan("params.require(:account).permit(:name, *extra)")
      draft = described_class.draft(model: GenUser, scan: unparsed)
      expect(draft).to match(/# TODO: could not parse from the permit call: \*extra/)
    end

    it "produces a draft that loads even with virtual and nested TODO fields" do
      d = draft
      klass = permittable_class { class_eval(d) }
      rule = klass.permit_rule_for("create")
      expect(rule[:root]).to eq(:account)
      expect(rule[:fields].map { |f| f[:name] }).to include(:name, :password_confirmation, :tag_names, :address)
    end
  end

  describe ".draft from a scan alone" do
    let(:scan) { described_class.scan("params.permit(:q, :page)") }
    let(:draft) { described_class.draft(scan: scan) }

    it "stays rootless, omits model:, and asks for type confirmation" do
      expect(draft).to include("permit_params :create, :update, enforce: true, mode: :monitor do")
      expect(draft).not_to include("root:")
      expect(draft).not_to include("model:")
      expect(draft).to match(/optional :q, :string\s+# TODO: confirm the type/)
      expect(draft).to match(/optional :page, :string\s+# TODO: confirm the type/)
    end
  end

  # permit_params refuses a rootless router key at class load, so a draft
  # that declared one would raise the moment it was pasted.
  describe ".draft of a rootless scan that permits a router key" do
    let(:scan) { described_class.scan("params.permit(:name, :controller, :action, :format)") }
    let(:draft) { described_class.draft(scan: scan) }

    it "drafts them as TODOs, and the draft loads in a controller" do
      expect(draft).to include("# TODO: controller is a router key", "# TODO: action is a router key")
      expect(draft).not_to match(/^\s*(?:required|optional|array) :(?:controller|action)/)
      expect(draft).to include("optional :format, :string")
      expect(draft).to include("optional :name, :string")
      drafted = draft
      expect { IntegrationHarness.build_controller { include(Permittable).then { class_eval(drafted) } } }.not_to raise_error
    end

    it "drafts a router key permitted as a nested hash as a TODO, dropping the block and its end" do
      %w[action controller].each do |key|
        nested = described_class.draft(scan: described_class.scan("params.permit(:name, #{key}: [:kind, :step])"))
        expect(nested).to include("# TODO: #{key} is a router key")
        expect(nested).not_to match(/#{key}.*\bdo\b/)
        expect(nested).not_to include(":kind")
        drafted = nested
        expect { IntegrationHarness.build_controller { include(Permittable).then { class_eval(drafted) } } }.not_to raise_error
      end
    end

    it "keeps one under a root, where the client sends it" do
      rooted = described_class.draft(scan: described_class.scan("params.require(:job).permit(:name, :action)"))
      expect(rooted).to include("optional :action, :string")
    end
  end

  describe ".scan across calls with different envelopes" do
    it "keeps a Rails 8 scaffold's separate `expect(:id)` out of the envelope" do
      scan = described_class.scan(<<~RUBY)
        def set_post
          @post = Post.find(params.expect(:id))
        end

        def post_params
          params.expect(post: [:title, :body])
        end
      RUBY
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title body])
      expect(scan.route_params).to eq([":id"])
      expect(scan.unparsed).to eq([])
    end

    it "gives the envelope a tie with a rootless call, so a one-field scaffold keeps its root" do
      scan = described_class.scan("Post.find(params.expect(:id))\nparams.expect(post: [:title])")
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title])
      expect(scan.route_params).to eq([":id"])
    end

    it "keeps a rootless permit call out of the envelope, wherever it appears" do
      scan = described_class.scan(<<~RUBY)
        def index
          @posts = Post.page(params.permit(:page, :per_page))
        end

        def post_params
          params.require(:post).permit(:title, :body, :published)
        end
      RUBY
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title body published])
      expect(scan.rootless).to eq([":page", ":per_page"])
    end

    it "roots nothing when the model is known and the rootless calls carry the most fields" do
      scan = described_class.scan(<<~RUBY, model: named_model("Article"))
        def index = params.require(:filter).permit(:q)
        def create = params.permit(:title, :body, :published)
      RUBY
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[title body published])
      expect(scan.other_envelopes).to eq(filter: ["params.require(:filter).permit(:q)"])
      expect(scan.rootless).to eq([])
    end

    it "prefers an envelope with a parsed field to rootless calls when the model is not known, as before" do
      scan = described_class.scan("params.require(:post).permit(:title)\nparams.permit(:page, :per_page)")
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title])
      expect(scan.rootless).to eq([":page", ":per_page"])
    end

    it "does not call a losing rootless call's keys route params" do
      source = "params.permit(:title, :body)\nparams.require(:filter).permit(:q)"
      draft = described_class.draft(scan: described_class.scan(source))
      expect(draft).to include("root: :filter")
      expect(draft).to include("# TODO: outside the filter envelope, so not in this contract: :title")
      expect(draft).not_to include("route or query param")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[q])
    end

    it "quotes a multi-line losing permit call on one line" do
      scan = described_class.scan("params.require(:search).permit(\n  :q\n)\nparams.require(:post).permit(:title, :body)")
      expect(scan.other_envelopes).to eq(search: ["params.require(:search).permit(:q)"])
    end

    it "lets rootless calls with fields beat an envelope with none when the model is not known" do
      scan = described_class.scan("params.expect(search: FILTERS)\nparams.permit(:title, :body)")
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[title body])
      expect(scan.other_envelopes).to eq(search: ["search: FILTERS"])
      expect(load_draft(described_class.draft(scan: scan))[:fields].map { |f| f[:name] }).to eq(%i[title body])
    end

    it "lets an envelope with no parsed field win only over rootless calls with none either" do
      scan = described_class.scan("params.require(:post).permit(*PERMITTED)\nparams.permit(*KEYS)")
      expect(scan.root).to eq(:post)
      scan = described_class.scan("params.require(:post).permit(*PERMITTED)\nparams.permit(:page)")
      expect(scan.root).to be_nil
      expect(load_draft(described_class.draft(scan: scan))[:fields].map { |f| f[:name] }).to eq(%i[page])
    end

    it "keeps a second permit envelope visible rather than merging it into the first" do
      scan = described_class.scan(<<~RUBY)
        params.require(:post).permit(:title, :body)
        params.require(:search).permit(:q, tags: [])
      RUBY
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title body])
      expect(scan.arrays).to eq([])
      expect(scan.other_envelopes).to eq(search: ["params.require(:search).permit(:q, tags: [])"])
    end

    it "roots the draft at the envelope with the most fields, not a search form seen first" do
      scan = described_class.scan(<<~RUBY)
        def index = params.require(:search).permit(:q)
        def create = params.require(:post).permit(:title, :body)
      RUBY
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title body])
      expect(scan.other_envelopes).to eq(search: ["params.require(:search).permit(:q)"])
    end

    it "breaks a tie by source order, whichever call spelling comes first" do
      scan = described_class.scan("params.expect(post: [:title])\nparams.require(:search).permit(:q)")
      expect(scan.root).to eq(:post)
      expect(scan.other_envelopes).to eq(search: ["params.require(:search).permit(:q)"])
    end

    it "counts only parsed fields, not arguments it could not read" do
      scan = described_class.scan("params.require(:search).permit(:q)\nparams.require(:post).permit(*PERMITTED, **opts)")
      expect(scan.root).to eq(:search)
      expect(scan.other_envelopes).to eq(post: ["params.require(:post).permit(*PERMITTED, **opts)"])
    end

    it "counts every envelope of an expect call, so a second one can be the chosen root" do
      scan = described_class.scan(<<~RUBY)
        params.expect(post: [:title], comment: [:body])
        params.expect(comment: [:body, :author])
      RUBY
      expect(scan.root).to eq(:comment)
      expect(scan.scalars).to eq(%i[body author])
      expect(scan.other_envelopes).to eq(post: ["post: [:title]"])
    end

    it "still drafts a file of only rootless calls as scalars" do
      scan = described_class.scan("params.permit(:q)\nparams.expect(:page)")
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[q page])
      expect(scan.unparsed).to eq([])
    end

    it "does not mistake a spaced `tag_names: [ ]` for an envelope" do
      scan = described_class.scan("params.expect(tag_names: [ ])")
      expect(scan.root).to be_nil
      expect(scan.arrays).to eq(%i[tag_names])
    end
  end

  describe ".draft of calls kept out of the contract" do
    let(:draft) do
      described_class.draft(scan: described_class.scan(<<~RUBY))
        Post.find(params.expect(:id))
        params.require(:search).permit(:q)
        params.require(:post).permit(:title, :body, *EXTRA)
      RUBY
    end

    it "says why each one is a TODO, and does not call parsed arguments unparsable" do
      expect(draft).to include("# TODO: belongs to another envelope (search): params.require(:search).permit(:q)")
      expect(draft).to include("# TODO: route or query param, not a body field: :id")
      expect(draft).to include("# TODO: could not parse from the permit call: *EXTRA")
      expect(draft.scan("could not parse").size).to eq(1)
      expect(load_draft(draft)[:root]).to eq(:post)
    end
  end

  describe ".draft of a scanned key that is not a bare symbol" do
    it "quotes it, so the draft is valid Ruby" do
      draft = described_class.draft(scan: described_class.scan('params.require(:user).permit("2fa", codes: ["2fa"])'))
      expect(draft).to include(%(optional :"2fa", :string # TODO: confirm the type))
      expect(draft).to include("optional :codes do")
      expect(draft).to include(%(  optional :"2fa", :string))
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[2fa codes])
    end
  end

  describe ".scan of a key permitted in two shapes" do
    it "keeps the richer shape and names the conflict" do
      scan = described_class.scan(<<~RUBY)
        params.require(:user).permit(:tags, :address, :items)
        params.require(:user).permit(tags: [], address: [:city], items: [:sku])
        params.expect(user: [items: [[:sku, :qty]]])
      RUBY
      expect(scan.scalars).to eq([])
      expect(scan.arrays).to eq(%i[tags])
      expect(scan.nested).to eq(address: %i[city])
      expect(scan.nested_arrays).to eq(items: %i[sku qty])
      expect(scan.conflicts).to contain_exactly(
        "tags is permitted as both a scalar and an array — drafted as the array",
        "address is permitted as both a scalar and a nested hash — drafted as the nested hash",
        "items is permitted as a scalar, a nested hash and an array of hashes — " \
        "drafted as the array of hashes with the nested hash's sub-keys merged in, dropping the scalar"
      )
    end

    it "merges the sub-keys of a nested hash into the array of hashes that wins" do
      scan = described_class.scan("params.require(:u).permit(items: [:sku, :name])\nparams.expect(u: [items: [[:qty]]])")
      expect(scan.nested).to eq({})
      expect(scan.nested_arrays).to eq(items: %i[qty sku name])
      expect(scan.conflicts).to contain_exactly(
        "items is permitted as both a nested hash and an array of hashes — " \
        "drafted as the array of hashes with the nested hash's sub-keys merged in"
      )
    end

    it "names every shape when a scalar joins shapes that accept different input" do
      scan = described_class.scan("params.require(:u).permit(:name, :tags, tags: [])\nparams.require(:u).permit(tags: [:a])")
      expect(scan.scalars).to eq(%i[name])
      expect(scan.conflicts).to contain_exactly(
        "tags is permitted as a scalar, an array and a nested hash, which accept different input — " \
        "drafted as none of them; declare the shape its actions share"
      )
    end

    it "reads an empty nested list as unparsable, never as an empty block" do
      scan = described_class.scan("params.require(:u).permit(:name, meta: [ , ])\nparams.expect(u: [opts: [[ ]]])")
      expect(scan.nested).to eq({})
      expect(scan.nested_arrays).to eq({})
      expect(scan.unparsed).to eq(["meta: [ , ]", "opts: [[ ]]"])
      expect(load_draft(described_class.draft(scan: scan))[:fields].map { |f| f[:name] }).to eq(%i[name])
    end

    it "drafts neither of an array and a nested hash, which accept different input" do
      source = "params.require(:u).permit(:name, tags: [])\nparams.require(:u).permit(tags: [:a])"
      scan = described_class.scan(source)
      expect(scan.arrays).to eq([])
      expect(scan.nested).to eq({})
      expect(scan.conflicts).to contain_exactly(
        "tags is permitted as both an array and a nested hash, which accept different input — " \
        "drafted as neither; declare the shape its actions share"
      )
      draft = described_class.draft(scan: scan)
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[name])
    end

    it "drafts neither of an array of scalars and an array of hashes" do
      scan = described_class.scan("params.expect(u: [:name, tags: []])\nparams.expect(u: [tags: [[:a]]])")
      expect(scan.arrays).to eq([])
      expect(scan.nested_arrays).to eq({})
      expect(scan.conflicts.first).to start_with("tags is permitted as both an array and an array of hashes")
    end

    it "drafts each key once, so the draft loads" do
      draft = described_class.draft(scan: described_class.scan(<<~RUBY))
        params.require(:user).permit(:tags, :address)
        params.require(:user).permit(tags: [], address: [:city])
      RUBY
      rule = load_draft(draft)
      expect(rule[:fields].map { |f| f[:name] }).to eq(%i[tags address])
      expect(draft).to include("# TODO: tags is permitted as both a scalar and an array — drafted as the array")
    end
  end

  describe ".draft when the scan found calls but no fields" do
    before do
      ActiveRecord::Schema.define do
        create_table :gen_notes do |t|
          t.string :title, null: false
          t.text   :body
        end
      end
      stub_const("GenNote", Class.new(TestModel) { self.table_name = "gen_notes" })
    end

    after { ActiveRecord::Base.connection.drop_table(:gen_notes, if_exists: true) }

    it "falls back to the columns, keeps the TODO, and loads" do
      scan = described_class.scan("params.require(:note).permit(*PERMITTED)")
      draft = described_class.draft(model: GenNote, scan: scan)
      expect(draft).to include("root: :note, model: GenNote")
      expect(draft).to include("required :title, :string")
      expect(draft).to include("optional :body, :string")
      expect(draft).to include("# TODO: could not parse from the permit call: *PERMITTED")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title body])
    end

    it "keeps a rootless scan rootless, with the columns at the top level" do
      draft = described_class.draft(model: GenNote, scan: described_class.scan("params.permit(*KEYS)"))
      # title is NOT NULL, so the fallback splits into :create and :update
      # like any column draft — both rootless.
      expect(draft).to include("permit_params :create, model: GenNote, enforce: true, mode: :monitor do")
      expect(draft).to include("permit_params :update, model: GenNote, enforce: true, mode: :monitor do")
      rule = load_draft(draft)
      expect(rule[:root]).to be(false) # a rule stores "no envelope" as root: false
      expect(rule[:fields].map { |f| f[:name] }).to eq(%i[title body])
    end

    it "returns nil when there are no columns to fall back to either" do
      expect(described_class.draft(scan: described_class.scan("params.permit(*KEYS)"))).to be_nil
    end
  end

  describe ".scan of single-key route-param lookups" do
    it "keeps the scaffold's root beside a rootless filter call" do
      scan = described_class.scan(<<~RUBY)
        def set_post = @post = Post.find(params.expect(:id))
        def index = Post.page(params.permit(:page))
        def post_params = params.expect(post: [:title])
      RUBY
      expect(scan.root).to eq(:post)
      expect(scan.scalars).to eq(%i[title])
      expect(scan.route_params).to eq([":id"])
      expect(scan.rootless).to eq([":page"])
    end

    it "never drafts `:id` or a `*_id` lookup as a field, even when the rootless calls win" do
      scan = described_class.scan(<<~RUBY)
        @post = Post.find(params.expect(:id))
        @user = User.find(params.expect(:user_id))
        params.permit(:q, :page)
      RUBY
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[q page])
      expect(scan.route_params).to eq([":id", ":user_id"])
    end

    it "still counts `:id` inside a call with other keys" do
      scan = described_class.scan("params.expect(:id, :q)")
      expect(scan.root).to be_nil
      expect(scan.scalars).to eq(%i[id q])
    end

    it "drafts a single-key permit of a `*_id` key, which is a mass-assignment filter, as before" do
      scan = described_class.scan("params.permit(:group_id)")
      expect(scan.scalars).to eq(%i[group_id])
      expect(scan.route_params).to eq([])
      draft = described_class.draft(scan: scan)
      expect(draft).to include("optional :group_id, :string # TODO: confirm the type")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[group_id])
    end

    it "returns nil for a model-less file of only route-param lookups" do
      expect(described_class.draft(scan: described_class.scan("Post.find(params.expect(:id))"))).to be_nil
    end
  end

  describe ".scan of a key the winning root also drafts" do
    it "does not also call a route-param lookup of that key a TODO" do
      draft = described_class.draft(scan: described_class.scan(<<~RUBY))
        Group.find(params.expect(:group_id))
        params.expect(post: [:title, :group_id])
      RUBY
      expect(draft).to include("optional :group_id, :string # TODO: confirm the type")
      expect(draft).not_to include("# TODO: route or query param, not a body field: :group_id")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title group_id])
    end

    it "does not also call a losing rootless call's copy of that key a TODO" do
      scan = described_class.scan("params.require(:post).permit(:title)\nparams.permit(:title, :page)")
      expect(scan.scalars).to eq(%i[title])
      expect(scan.rootless).to eq([":page"])
    end

    it "keeps the TODO for a shaped copy, whose sub-keys the drafted field may not have" do
      scan = described_class.scan("params.require(:post).permit(tags: [:a])\nparams.permit(tags: [:z])")
      expect(scan.nested).to eq(tags: %i[a])
      expect(scan.rootless).to eq(["tags: [:z]"])
    end

    it "keeps the TODO for a key the root drafts in no shape" do
      scan = described_class.scan("params.expect(:tags, u: [:name, tags: []])\nparams.expect(u: [tags: [:a]])")
      expect(scan.undecided).to eq(%i[tags])
      expect(scan.route_params).to eq([":tags"])
    end
  end

  describe ".scan of an expect envelope spelled with a constant" do
    it "reads `post: PERMITTED_PARAMS` as the post envelope, with fields it cannot parse" do
      scan = described_class.scan("params.expect(post: PERMITTED_PARAMS)")
      expect(scan.root).to eq(:post)
      expect(scan.unparsed).to eq(["PERMITTED_PARAMS"])
      expect(scan).not_to be_fields
    end

    it "quotes a losing constant envelope as the source spells it" do
      draft = described_class.draft(scan: described_class.scan("params.expect(post: PERMITTED)\nparams.require(:search).permit(:q)"))
      expect(draft).to include("# TODO: belongs to another envelope (post): post: PERMITTED")
      expect(load_draft(draft)[:root]).to eq(:search)
    end
  end

  # RuboCop's default Style/SymbolArray and Style/WordArray rewrite
  # `[:name, :email]` into `%i[name email]`, and Rails reads the two alike.
  describe ".scan of %i and %w word lists" do
    it "reads `user: %i[name email]` as the user envelope, so the enforced draft accepts the form" do
      scan = described_class.scan("params.expect(user: %i[name email])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name email])
      expect(scan.unparsed).to eq([])

      enforced = described_class.draft(scan: scan).gsub("mode: :monitor", "mode: :enforce")
      request = controller(permittable_class { class_eval(enforced) }, params: { user: { name: "Jo", email: "jo@x.io" } })
      expect(request.permitted_params.to_h).to eq("name" => "Jo", "email" => "jo@x.io")
    end

    it "reads %I, %w and %W, over several lines, with any delimiter but a parenthesis" do
      ["%I[name email]", "%w{name email}", "%W<name email>", "%i|name email|", "%i[\n  name\n  email\n]"].each do |list|
        scan = described_class.scan("params.expect(user: #{list})")
        expect([scan.root, scan.scalars, scan.unparsed]).to eq([:user, %i[name email], []]), list
      end
    end

    it "reads a list given to permit, splatted or not, and as a nested hash's or an array's keys" do
      scan = described_class.scan("params.require(:user).permit(%i[name], *%w[email], [:age], address: %i[city zip], tags: %i[])")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[name email age])
      expect(scan.nested).to eq(address: %i[city zip])
      expect(scan.arrays).to eq(%i[tags])
      expect(scan.unparsed).to eq([])
    end

    it "reads an empty word list as the array-of-scalars root `[]` is" do
      scan = described_class.scan("params.expect(tag_names: %i[])")
      expect(scan.root).to be_nil
      expect(scan.arrays).to eq(%i[tag_names])
    end

    it "keeps the root when a word list sits beside other fields, and spells it into scalars" do
      # Rails flattens `[%i[name email], :age]` to `[:name, :email, :age]`: a
      # list is an array of hashes only when it is the outer list's one element.
      ["[%i[name email], :age]", "[[:name, :email], :age]", "[:age, %w[name email]]"].each do |fields|
        scan = described_class.scan("params.expect(user: #{fields})")
        expect([scan.root, scan.scalars.sort, scan.unparsed]).to eq([:user, %i[age email name], []]), fields
      end

      scan = described_class.scan("params.expect(user: [%i[name email], :age])")
      enforced = described_class.draft(scan: scan).gsub("mode: :monitor", "mode: :enforce")
      request = controller(permittable_class { class_eval(enforced) }, params: { user: { name: "Jo", email: "jo@x.io", age: "3" } })
      expect(request.permitted_params.to_h).to eq("name" => "Jo", "email" => "jo@x.io", "age" => "3")

      scan = described_class.scan("params.expect(user: [%i[name email]])")
      expect(scan.root).to be_nil
      expect(scan.nested_arrays).to eq(user: %i[name email])
    end

    it "does not take a comma as a word list's delimiter, nor cut `%w,name email,` into pieces" do
      scan = described_class.scan("params.require(:user).permit(:id, %w,name email,)")
      expect(scan.root).to eq(:user)
      expect(scan.scalars).to eq(%i[id])
      expect(scan.unparsed).to eq(["%w,name email,"])
    end

    it "keeps the root of an envelope whose value it cannot read, with a TODO for the value" do
      ["%i[first-name]", "%I[name \#{prefix}_email]", "permitted_keys"].each do |value|
        scan = described_class.scan("params.expect(user: #{value})")
        expect([scan.root, scan.unparsed]).to eq([:user, [value]]), value
      end

      draft = described_class.draft(scan: described_class.scan("params.expect(user: %i[name first-name])\nparams.permit(:page)"))
      expect(draft).to include("# TODO: belongs to another envelope (user): user: %i[name first-name]")
    end
  end

  describe ".scan of a body shape beside an expect envelope" do
    it "says it is outside the envelope rather than calling it a route param" do
      draft = described_class.draft(scan: described_class.scan("params.expect(:id, post: [:title], tag_names: [])"))
      expect(draft).to include("# TODO: route or query param, not a body field: :id")
      expect(draft).to include("# TODO: outside the post envelope, so not in this contract: tag_names: []")
      expect(draft).not_to include("route or query param, not a body field: tag_names")
      expect(load_draft(draft)[:root]).to eq(:post)
    end

    it "says it was sent beside another envelope when the rootless calls won" do
      source = "params.expect(post: [:title], tag_names: [])\nparams.permit(:q, :page)"
      draft = described_class.draft(scan: described_class.scan(source, model: named_model("Article")))
      expect(draft).to include("# TODO: sent beside another envelope, so not in this contract: tag_names: []")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[q page])
    end
  end

  describe ".for_controller when an envelope is the model's own" do
    before do
      ActiveRecord::Schema.define do
        create_table :gen_posts do |t|
          t.string :title, null: false
          t.text   :body
        end
      end
      stub_const("GenPost", Class.new(TestModel) { self.table_name = "gen_posts" })
    end

    after { ActiveRecord::Base.connection.drop_table(:gen_posts, if_exists: true) }

    let(:controller) { Class.new { def self.controller_name = "gen_posts" } }

    it "roots the draft at the model's envelope, whatever the scores say" do
      source = "params.require(:search).permit(:q, :sort, :page)\nparams.expect(gen_post: [:title])"
      expect(described_class.scan(source, model: GenPost).root).to eq(:gen_post)
      draft = described_class.for_controller(controller, source: source)
      expect(draft).to include("root: :gen_post, model: GenPost")
      expect(draft).to include("# TODO: belongs to another envelope (search): params.require(:search).permit(:q, :sort, :page)")
      expect(load_draft(draft)[:root]).to eq(:gen_post)
    end

    it "counts the root of a call it cannot read toward the model's envelope, and still reads no field from it" do
      draft = described_class.for_controller(controller, source: <<~RUBY)
        def index = params.permit(:page)
        def update = params.require(:gen_post).permit(policy(@post).permitted_attributes)
      RUBY
      expect(draft).to include("root: :gen_post, model: GenPost").and include("required :title, :string")
      expect(draft).to include("# TODO: outside the gen_post envelope, so not in this contract: :page")
      expect(draft).to include("# TODO: could not read this params call; declare its fields by hand: params.require(:gen_post)")
    end

    it "counts the root of an expect call it cannot read toward the model's envelope" do
      source = "params.permit(:page)\nparams.expect(gen_post: [:title, *policy(@p).extra])"
      scan = described_class.scan(source, model: GenPost)
      expect([scan.root, scan.scalars, scan.unread.size]).to eq([:gen_post, [], 1])
    end

    it "lets the root of a call it cannot read compete with a rootless call's fields" do
      source = "def index = params.permit(:page)\nparams.require(:gen_user).permit(policy(@post).permitted_attributes)"
      [nil, GenPost].each do |model|
        scan = described_class.scan(source, model: model)
        expect([scan.root, scan.scalars, scan.unread.size]).to eq([:gen_user, [], 1])
      end
    end

    it "roots a draft at the envelope of the only call, even one it cannot read" do
      scan = described_class.scan("params.require(:post_form).permit(*policy(@p).keys)", model: GenPost)
      expect([scan.root, scan.scalars, scan.calls]).to eq([:post_form, [], 0])
      expect(scan.unread.size).to eq(1)
    end

    it "roots at the model's envelope even with no parsed fields, and falls back to the columns" do
      draft = described_class.for_controller(controller, source: <<~RUBY)
        def index = Post.page(params.permit(:page))
        def gen_post_params = params.require(:gen_post).permit(*PERMITTED)
      RUBY
      expect(draft).to include("root: :gen_post, model: GenPost")
      expect(draft).to include("required :title, :string")
      expect(draft).to include("# TODO: could not parse from the permit call: *PERMITTED")
      expect(draft).to include("# TODO: outside the gen_post envelope, so not in this contract: :page")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title body])
    end

    it "roots at the model when the only readable call is a route-param lookup" do
      draft = described_class.for_controller(controller, source: <<~RUBY)
        def set_post = @post = GenPost.find(params.expect(:id))
        def gen_post_params = params.require(:gen_post).permit(policy(@post).permitted_attributes)
      RUBY
      expect(draft).to include("root: :gen_post, model: GenPost")
      expect(draft).to include("# TODO: route or query param, not a body field: :id")
      expect(load_draft(draft)[:root]).to eq(:gen_post)
    end

    it "falls back to the columns for a constant envelope" do
      draft = described_class.for_controller(controller, source: "params.expect(gen_post: PERMITTED_PARAMS)")
      expect(draft).to include("root: :gen_post, model: GenPost")
      expect(draft).to include("# TODO: could not parse from the permit call: PERMITTED_PARAMS")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title body])
    end

    it "scores the envelopes as before when none is the model's" do
      source = "params.require(:search).permit(:q, :sort)\nparams.require(:post).permit(:title)"
      expect(described_class.scan(source, model: GenPost).root).to eq(:search)
    end
  end

  describe ".draft falling back to the columns beside keys the scan did not draft" do
    before do
      ActiveRecord::Schema.define do
        create_table :gen_tasks do |t|
          t.string  :title
          t.string  :tags
          t.integer :project_id
        end
      end
      stub_const("GenTask", Class.new(TestModel) { self.table_name = "gen_tasks" })
    end

    after { ActiveRecord::Base.connection.drop_table(:gen_tasks, if_exists: true) }

    it "does not declare a column whose shape the scan could not decide" do
      scan = described_class.scan("params.permit(tags: [])\nparams.permit(tags: [:a])")
      draft = described_class.draft(model: GenTask, scan: scan)
      expect(draft).to include("permit_params :create, :update, model: GenTask, enforce: true, mode: :monitor do")
      expect(draft).to include("# TODO: tags is permitted as both an array and a nested hash")
      expect(draft).not_to include("optional :tags")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title project_id])
    end

    it "still declares a column for a key a losing rootless call permitted, without a TODO saying it is not" do
      scan = described_class.scan("params.require(:gen_task).permit(*PERMITTED)\nparams.permit(:title, :page)", model: GenTask)
      draft = described_class.draft(model: GenTask, scan: scan)
      expect(draft).to include("root: :gen_task, model: GenTask")
      expect(draft).not_to include("not in this contract: :title")
      expect(draft).to include("# TODO: outside the gen_task envelope, so not in this contract: :page")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title tags project_id])
    end

    it "does not declare a column the scan read as a route param" do
      draft = described_class.draft(model: GenTask, scan: described_class.scan("GenTask.where(project_id: params.expect(:project_id))"))
      expect(draft).to include("root: :gen_task, model: GenTask")
      expect(draft).to include("# TODO: route or query param, not a body field: :project_id")
      expect(draft).not_to include("optional :project_id")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title tags])
    end
  end

  describe ".draft when no line would declare a field" do
    before do
      ActiveRecord::Schema.define do
        create_table(:gen_blobs) { |t| t.binary :data }
        create_table :gen_files do |t|
          t.string :name
          t.binary :data
        end
      end
      stub_const("GenBlob", Class.new(TestModel) { self.table_name = "gen_blobs" })
      stub_const("GenFile", Class.new(TestModel) { self.table_name = "gen_files" })
    end

    after do
      ActiveRecord::Base.connection.drop_table(:gen_blobs, if_exists: true)
      ActiveRecord::Base.connection.drop_table(:gen_files, if_exists: true)
    end

    it "falls back to the columns when every scanned key is a column with no contract type" do
      draft = described_class.draft(model: GenFile, scan: described_class.scan("params.require(:upload).permit(:data)"))
      expect(draft).to include("root: :upload, model: GenFile")
      expect(draft).to include("optional :name, :string")
      expect(draft).to include("# TODO: data (binary) has no contract type")
      expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[name])
    end

    it "returns nil when the columns cannot declare a field either" do
      expect(described_class.draft(model: GenBlob, scan: described_class.scan("params.require(:upload).permit(:data)")))
        .to be_nil
    end

    it "returns nil for a model whose only columns have no contract type" do
      expect(described_class.draft(model: GenBlob)).to be_nil
    end

    context "when the model's own envelope cannot be drafted" do
      let(:controller) { Class.new { def self.controller_name = "gen_blobs" } }

      it "drafts the next envelope instead of nothing" do
        source = "params.require(:gen_blob).permit(:data)\nparams.require(:post).permit(:title, :body)"
        draft = described_class.for_controller(controller, source: source)
        expect(draft).to include("root: :post, model: GenBlob")
        expect(draft).to include("# TODO: belongs to another envelope (gen_blob): params.require(:gen_blob).permit(:data)")
        expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[title body])
      end

      it "drafts the rootless calls instead of nothing" do
        draft = described_class.for_controller(controller, source: "params.permit(:page)\nparams.require(:gen_blob).permit(:data)")
        expect(draft).to include("permit_params :create, :update, model: GenBlob, enforce: true, mode: :monitor do")
        expect(load_draft(draft)[:fields].map { |f| f[:name] }).to eq(%i[page])
      end

      it "still returns nil when no candidate can be drafted" do
        expect(described_class.for_controller(controller, source: "params.require(:gen_blob).permit(:data)")).to be_nil
      end
    end
  end

  describe "every scan-driven draft loads" do
    [
      "params.require(:post).permit(:title, :body)",
      "params.permit(:q, :page)",
      "params.expect(post: [:title, tags: [], address: [:city], items: [[:sku]]])",
      "@post = Post.find(params.expect(:id))\nparams.expect(post: [:title])",
      "params.permit(:page)\nparams.require(:post).permit(:title)\nparams.require(:search).permit(:q)",
      "params.permit(:title, :body)\nparams.require(:filter).permit(:q)",
      "params.expect(post: [:title], comment: [:body, :author])",
      "params.require(:u).permit(:tags, :address)\nparams.require(:u).permit(tags: [], address: [:city])",
      "params.require(:u).permit(:name, items: [:sku])\nparams.expect(u: [items: [[:qty]]])",
      "params.require(:u).permit(:name, tags: [])\nparams.require(:u).permit(tags: [:a])",
      'params.permit("2fa", codes: ["2fa"])',
      "params.expect(tag_names: [ ])",
      "Post.find(params.expect(:id))\nparams.permit(:page)\nparams.expect(post: [:title])",
      "params.permit(:page)\nparams.expect(post: [:title], tag_names: [])",
      "params.require(:u).permit(:name, meta: [ , ], opts: [[ ]])",
      "params.expect(u: [:name, meta: [[ ]]])",
      "params.expect(post: %i[title body], items: [%i[sku]])",
      "params.require(:u).permit(*%i[name], address: %w[city], tags: %i[], meta: %i[a-b])"
    ].each do |source|
      it "loads the draft of #{source.inspect}" do
        expect { load_draft(described_class.draft(scan: described_class.scan(source))) }.not_to raise_error
      end
    end
  end

  describe ".draft with nothing to go on" do
    it "returns nil" do
      expect(described_class.draft).to be_nil
      expect(described_class.draft(scan: described_class.scan("def index; end"))).to be_nil
    end
  end

  describe ".for_controller" do
    before do
      ActiveRecord::Schema.define do
        create_table :gen_posts do |t|
          t.string :title, null: false
        end
      end
      stub_const("GenPost", Class.new(TestModel) { self.table_name = "gen_posts" })
    end

    after { ActiveRecord::Base.connection.drop_table(:gen_posts, if_exists: true) }

    it "infers the model from controller_name and scans the given source" do
      controller = Class.new do
        def self.controller_name = "gen_posts"
      end
      source = "params.require(:gen_post).permit(:title, :draft_token)"
      draft = described_class.for_controller(controller, source: source)
      expect(draft).to include("root: :gen_post, model: GenPost")
      expect(draft).to include("required :title, :string")
      expect(draft).to include("optional :draft_token, :string, virtual: true")
    end

    it "keeps the model's root when the permit call is on a helper that only ends in params" do
      controller = Class.new { def self.controller_name = "gen_posts" }
      source = <<~RUBY
        def post_params = params.require(:gen_post)
        def create_params = post_params.permit(:title)
      RUBY
      draft = described_class.for_controller(controller, source: source)
      expect(draft).to include("root: :gen_post, model: GenPost")
    end

    it "accepts an explicit model" do
      controller = Class.new { def self.controller_name = "whatever" }
      draft = described_class.for_controller(controller, model: GenPost)
      expect(draft).to include("model: GenPost")
    end

    it "returns nil when there is no model and no permit call to draft from" do
      controller = Class.new { def self.controller_name = "no_such_things" }
      expect(described_class.for_controller(controller, source: "def index; end")).to be_nil
    end

    # An action on Permittable.audit_ignore (see .targets) is left out of the
    # draft rather than drafted and then ignored.
    context "with actions excepted" do
      let(:controller) { Class.new { def self.controller_name = "gen_posts" } }

      it "drafts only the rule for the action left, when the draft splits" do
        draft = described_class.for_controller(controller, except: [:create])
        expect(draft.scan(/permit_params :\w+/)).to eq(["permit_params :update"])
        expect(draft).to include("optional :title, :string")
        expect(draft).not_to include("required")

        draft = described_class.for_controller(controller, except: [:update])
        expect(draft.scan(/permit_params :\w+/)).to eq(["permit_params :create"])
        expect(draft).to include("required :title, :string")
        expect(load_draft(draft)).not_to be_nil
      end

      it "narrows a shared rule to the action left" do
        rootless = Class.new { def self.controller_name = "no_such_things" }
        draft = described_class.for_controller(rootless, source: "params.permit(:q)", except: [:create])
        expect(draft).to include("permit_params :update, enforce: true, mode: :monitor do")
      end

      it "drafts nothing when every action is excepted" do
        expect(described_class.for_controller(controller, except: %i[create update])).to be_nil
      end
    end
  end

  # What `permittable:generate` drafts when no controller is named: each
  # controller with no contract yet, and the actions to leave out of its
  # draft — none of what the audit ignores, so ActiveStorage's direct
  # uploads controller is no longer drafted.
  describe ".targets" do
    def named_controller(path, &body)
      Class.new(FakeController, &body).tap do |klass|
        klass.define_singleton_method(:controller_path) { path }
        klass.define_singleton_method(:name) { "#{path.camelize}Controller" }
      end
    end

    let(:users) { named_controller("users") }
    let(:uploads) { named_controller("active_storage/direct_uploads") }
    let(:covered) do
      named_controller("orders") do
        include Permittable

        permit_params(:create) { required :sku, :string }
      end
    end

    after { Permittable.audit_ignore = nil }

    it "skips covered controllers and controllers on the ignore list" do
      targets = described_class.targets([users, uploads, covered], ignore: ["active_storage/direct_uploads"], root: nil)
      expect(targets).to eq(users => [])
    end

    it "leaves an ignored action out of its controller's draft" do
      expect(described_class.targets([users], ignore: ["users#create"], root: nil)).to eq(users => [:create])
    end

    it "skips a controller whose drafted actions are all ignored" do
      expect(described_class.targets([users], ignore: %w[users#create users#update], root: nil)).to eq({})
    end

    it "skips a controller whose source is outside the app root" do
      allow(Permittable::Audit).to receive(:source_path).and_call_original
      allow(Permittable::Audit).to receive(:source_path).with(uploads).and_return("/gems/activestorage/app/x.rb")
      expect(described_class.targets([users, uploads], ignore: [], root: "/srv/app")).to eq(users => [])
    end

    it "reads Permittable.audit_ignore by default" do
      Permittable.audit_ignore = ["users"]
      expect(described_class.targets([users])).to eq({})
    end

    # A draft for an action the controller does not define guards nothing,
    # and the audit lists it as stale. The audit's own reading of what a
    # controller defines decides (see Audit.missing_action?), so a real
    # ActionController is the thing to ask.
    context "with controllers that do not define every drafted action" do
      def real_controller(name, parent = ActionController::Base, &body)
        stub_const(name, Class.new(parent, &body))
      end

      let(:both) do
        real_controller("SweepPostsController") do
          def create = head(:created)
          def update = head(:ok)
        end
      end
      let(:sessions) do
        real_controller("SweepSessionsController") do
          def create = head(:created)
          def destroy = head(:no_content)
        end
      end
      let(:webhooks) { real_controller("SweepWebhooksController") { def receive = head(:accepted) } }

      it "drafts every action of a controller that defines them all" do
        expect(described_class.targets([both], ignore: [], root: nil)).to eq(both => [])
      end

      it "leaves out a drafted action the controller does not define" do
        expect(described_class.targets([sessions], ignore: [], root: nil)).to eq(sessions => [:update])
      end

      it "skips a controller that defines none of them" do
        base = real_controller("SweepApplicationController") { include Permittable }
        expect(described_class.targets([webhooks, base], ignore: [], root: nil)).to eq({})
      end

      it "counts an action a parent controller defines" do
        child = real_controller("SweepChildSessionsController", sessions)
        expect(described_class.targets([child], ignore: [], root: nil)).to eq(child => [:update])
      end

      it "takes every action as defined when the controller has an action_missing handler" do
        catch_all = real_controller("SweepCatchAllController") { def action_missing(_name, *) = head(:ok) }
        expect(described_class.targets([catch_all], ignore: [], root: nil)).to eq(catch_all => [])
      end

      it "takes both actions as defined when building the controller raises a ScriptError" do
        # Audit.dispatchable? builds the controller and rescues only a
        # StandardError, so this would otherwise end the whole sweep.
        abstract = real_controller("SweepAbstractController") do
          def initialize = raise(NotImplementedError, "subclass responsibility")
          def create = head(:created)
        end
        expect(described_class.targets([abstract, sessions], ignore: [], root: nil)).to eq(abstract => [], sessions => [:update])
        expect(described_class.undefined_actions(abstract)).to eq([])
      end

      it "adds an ignored action to the undefined ones" do
        targets = described_class.targets([sessions], ignore: ["sweep_sessions#create"], root: nil)
        expect(targets).to eq({})
        targets = described_class.targets([both], ignore: ["sweep_posts#create"], root: nil)
        expect(targets).to eq(both => [:create])
      end
    end
  end

  # A controller named to the task is drafted whole, even when covered or
  # ignored — but not for an action it does not define, unless it defines
  # neither: then the draft is the only thing the name could have asked for.
  describe ".named_target" do
    def real_controller(name, &body)
      stub_const(name, Class.new(ActionController::Base, &body))
    end

    it "leaves out the one drafted action the controller does not define" do
      sessions = real_controller("NamedSessionsController") do
        def create = head(:created)
      end
      expect(described_class.named_target(sessions)).to eq([:update])
    end

    it "leaves nothing out when the controller defines both" do
      both = real_controller("NamedBothController") do
        def create = head(:created)
        def update = head(:ok)
      end
      expect(described_class.named_target(both)).to eq([])
    end

    it "drafts both when the controller defines neither" do
      webhooks = real_controller("NamedWebhooksController") { def receive = head(:accepted) }
      expect(described_class.named_target(webhooks)).to eq([])
    end

    it "leaves nothing out of a controller that cannot list its actions" do
      expect(described_class.named_target(Class.new(FakeController))).to eq([])
    end
  end
end
