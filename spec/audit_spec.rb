RSpec.describe Permittable::Audit do
  def controller_class(name, &declaration)
    klass = Class.new(FakeController) do
      include Permittable

      class_eval(&declaration) if declaration
    end
    klass.define_singleton_method(:controller_path) { name }
    klass
  end

  # A controller that never included the concern — exactly the unguarded case
  # the audit exists to surface.
  def bare_class(name)
    Class.new(FakeController) { def self.name = "Bare" }.tap do |klass|
      klass.define_singleton_method(:controller_path) { name }
    end
  end

  let(:users) do
    controller_class("users") do
      permit_params :create, root: :user, model: nil, enforce: true do
        required :name, :string
      end
      permit_params :destroy, mode: :monitor do
        optional :reason, :string
      end
    end
  end

  let(:routes) do
    [{ controller: "users", action: "index", verb: "get", path: "/users" },
     { controller: "users", action: "create", verb: "post", path: "/users" },
     { controller: "users", action: "update", verb: "patch", path: "/users/{id}" },
     { controller: "users", action: "destroy", verb: "delete", path: "/users/{id}" },
     { controller: "legacy", action: "create", verb: "post", path: "/legacy" }]
  end

  let(:entries) { described_class.entries(controllers: [users, bare_class("legacy")], routes: routes) }

  after { Permittable.filter_parameter_registry.reset! }

  describe ".entries" do
    it "pairs every routed action with the rule a request would resolve to" do
      expect(entries.map { |e| [e.controller, e.action, e.covered?] }).to eq(
        [["legacy", "create", false],
         ["users", "index", false],
         ["users", "create", true],
         ["users", "destroy", true],
         ["users", "update", false]]
      )
    end

    it "reports the EFFECTIVE mode, since an audit runs inside the app that configures it" do
      expect(entries.find { |e| e.action == "create" && e.controller == "users" }.mode).to eq(:enforce)
      expect(entries.find { |e| e.action == "destroy" }.mode).to eq(:monitor)

      Permittable.mode = :monitor
      fresh = described_class.entries(controllers: [users], routes: routes)
      expect(fresh.find { |e| e.action == "create" }.mode).to eq(:monitor)
    ensure
      Permittable.mode = :enforce
    end

    it "covers controllers that never included the concern" do
      legacy = entries.first
      expect(legacy.covered?).to be(false)
      expect(legacy.mode).to be_nil
    end

    # Rails constantizes the route's controller key ("admin/posts" ->
    # Admin::PostsController), so an overridden controller_path (shared views)
    # changes neither where the route goes nor what the audit must report.
    context "when a controller overrides controller_path" do
      let(:routes) { [{ controller: "admin/posts", action: "create", verb: "post", path: "/admin/posts" }] }

      before do
        stub_const("Admin", Module.new)
        stub_const("Admin::PostsController", Class.new(ActionController::Metal) do
          def self.controller_path = "posts"
          def create = head(:created)
        end)
      end

      it "lists the routed action under the route's key, and flags the missing contract" do
        found = described_class.entries(controllers: [Admin::PostsController], routes: routes)
        expect(found.map { |e| [e.controller, e.action, e.covered?, e.body?] }).to eq([["admin/posts", "create", false, true]])
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(1)
      end

      it "does not call a contract on a routed action stale" do
        posts = Admin::PostsController
        posts.include(Permittable)
        posts.permit_params(:create) { required :name, :string }
        expect(described_class.stale(controllers: [posts], routes: routes)).to eq({})
      end

      it "takes the route key or the controller_path in an ignore entry, in the audit and in the generator alike" do
        %w[admin/posts posts admin/posts#create posts#create].each do |entry|
          found = described_class.entries(controllers: [Admin::PostsController], routes: routes, ignore: [entry], root: nil)
          expect(found.map(&:ignored)).to eq([:configured]), entry
          expect(described_class.unmatched_ignores(found, ignore: [entry])).to eq([]), entry
          expect(described_class.ignore_reason(Admin::PostsController, "create", ignore: [entry], root: nil)).to eq(:configured), entry
        end
      end

      # "posts" is another controller's route key here, so the entry names that
      # one: it must not also silence Admin::PostsController's uncovered row.
      it "does not let the controller_path silence a row when it is another controller's route key" do
        stub_const("PostsController", Class.new(ActionController::Metal) { def create = head(:created) })
        both = routes + [{ controller: "posts", action: "create", verb: "post", path: "/posts" }]
        classes = [PostsController, Admin::PostsController]
        found = described_class.entries(controllers: classes, routes: both, ignore: ["posts"], root: nil)
        expect(found.map { |e| [e.controller, e.ignored] }).to eq([["admin/posts", nil], ["posts", :configured]])
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(1)
        expect(described_class.unmatched_ignores(found, ignore: ["posts"])).to eq([])
        taken = described_class.taken_keys(classes, both)
        expect(described_class.ignore_reason(Admin::PostsController, "create", ignore: ["posts"], root: nil, taken: taken)).to be_nil
        expect(Permittable::Generator.targets(classes, ignore: ["posts"], root: nil).keys).to eq([Admin::PostsController])
      end

      it "names a stale contract by the route key, as the audit rows do" do
        posts = Admin::PostsController
        posts.include(Permittable)
        posts.permit_params(:archive) { required :name, :string }
        expect(described_class.stale(controllers: [posts], routes: routes)).to eq("admin/posts" => ["archive"])
      end

      it "resolves each route key once, however many controllers and routes there are" do
        stub_const("Admin::OtherController", Class.new(ActionController::Metal))
        classes = [Admin::PostsController, Admin::OtherController, users]
        many = routes + [{ controller: "admin/posts", action: "update", verb: "patch", path: "/admin/posts/{id}" },
                         { controller: "admin/other", action: "index", verb: "get", path: "/admin/other" }]
        expect(Permittable::OpenAPI).to receive(:routed_controller).with("admin/posts").once.and_call_original
        expect(Permittable::OpenAPI).to receive(:routed_controller).with("admin/other").once.and_call_original
        described_class.entries(controllers: classes, routes: many)
      end

      it "does not hand the route to another class that reports the key as its controller_path" do
        stub_const("Admin::OtherController", Class.new(ActionController::Metal) do
          def self.controller_path = "admin/posts"
        end)
        found = described_class.entries(controllers: [Admin::OtherController], routes: routes)
        expect(found).to be_empty
      end
    end

    it "knows which uncovered actions accept a request body" do
      uncovered = entries.reject(&:covered?)
      expect(uncovered.select(&:body?).map { |e| [e.controller, e.action] })
        .to eq([%w[legacy create], %w[users update]])
      expect(uncovered.reject(&:body?).map { |e| e.action }).to eq(["index"])
    end

    it "reports whether a rule guards its columns against the schema" do
      guarded = controller_class("guarded") do
        permit_params(:create, model: nil) { required :a, :string }
      end
      entry = described_class.entries(controllers: [guarded],
                                      routes: [{ controller: "guarded", action: "create", verb: "post", path: "/g" }]).first
      expect(entry.model).to be_nil
      expect(entry.unknown).to eq(:ignore)
    end

    it "expands a catch-all rule across every routed action of its controller" do
      catch_all = controller_class("things") { permit_params { optional :q, :string } }
      thing_routes = [{ controller: "things", action: "index", verb: "get", path: "/things" },
                      { controller: "things", action: "create", verb: "post", path: "/things" }]
      expect(described_class.entries(controllers: [catch_all], routes: thing_routes).map(&:covered?))
        .to eq([true, true])
    end

    it "counts a via: :all route as body-accepting when nothing covers it" do
      hooks = bare_class("webhooks")
      hook_routes = %w[get post put patch delete].map do |verb|
        { controller: "webhooks", action: "receive", verb: verb, path: "/hooks" }
      end
      found = described_class.entries(controllers: [hooks], routes: hook_routes)
      expect(found.map(&:verb)).to eq(%w[delete get patch post put])
      expect(described_class.summary(found)[:uncovered_with_body]).to eq(3)
    end

    # Rails dispatches a request to the first route matching its path and
    # verb. The audit reads the same descriptors as the export, so it lists
    # each verb on a path under the action Rails sends it to, and keeps every
    # route a constraint could still pass a request on to.
    context "when routes share a path and verb" do
      def descriptors(&draw)
        route_set = ActionDispatch::Routing::RouteSet.new
        route_set.draw(&draw)
        Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      end

      it "lists GET under the explicit route drawn first, with no phantom via: :all row" do
        routes = descriptors do
          get "hooks", to: "webhooks#index"
          match "hooks", to: "webhooks#receive", via: :all
        end
        found = described_class.entries(controllers: [bare_class("webhooks")], routes: routes)

        expect(found.map { |e| [e.verb, e.action] }).to contain_exactly(
          %w[get index], %w[post receive], %w[put receive], %w[patch receive], %w[delete receive]
        )
        expect(described_class.format(found)).not_to match(%r{GET\s+/hooks\s+receive})
        expect(described_class.summary(found)).to include(actions: 5, uncovered_with_body: 3)
      end

      # Rails never reaches the explicit route, so neither does the audit, and
      # a contract left on its action guards nothing.
      it "drops an explicit route an earlier via: :all route shadows, and calls its contract stale" do
        webhooks = controller_class("webhooks") { permit_params(:index) { optional :page, :integer } }
        routes = descriptors do
          match "hooks", to: "webhooks#receive", via: :all
          get "hooks", to: "webhooks#index"
        end
        found = described_class.entries(controllers: [webhooks], routes: routes)

        expect(found.map(&:action).uniq).to eq(["receive"])
        expect(found.map(&:verb)).to contain_exactly("get", "post", "put", "patch", "delete")
        expect(described_class.stale(controllers: [webhooks], routes: routes)).to eq("webhooks" => ["index"])
      end

      # The audit is a gate, so a constrained route must never hide the one
      # behind it: Rails sends every request the constraint turns away (here,
      # every non-admin POST) to the uncovered action, and dropping that row
      # would let `[strict]` pass over unguarded input.
      it "keeps counting an uncovered route behind a constrained one on the same path" do
        admin = Class.new { def self.matches?(_request) = true }
        guarded = controller_class("admin/settings") { permit_params(:update) { optional :theme, :string } }
        routes = descriptors do
          constraints(admin) { post "settings", to: "admin/settings#update" }
          post "settings", to: "settings#update"
        end
        found = described_class.entries(controllers: [guarded, bare_class("settings")], routes: routes)

        expect(found.map { |e| [e.controller, e.covered?] }).to eq([["admin/settings", true], ["settings", false]])
        expect(described_class.summary(found)).to include(actions: 2, uncovered_with_body: 1)
      end

      it "keeps a route behind a segment-constrained one reachable, so its contract is not stale" do
        posts = controller_class("posts") { permit_params(:by_slug) { optional :preview, :boolean } }
        routes = descriptors do
          get "posts/:id", to: "posts#show", constraints: { id: /\d+/ }
          get "posts/:id", to: "posts#by_slug"
        end

        expect(described_class.entries(controllers: [posts], routes: routes).map(&:action))
          .to contain_exactly("show", "by_slug")
        expect(described_class.stale(controllers: [posts], routes: routes)).to eq({})
      end
    end

    context "when a routed action has no action method" do
      # `resources :posts` routes all seven actions whether or not the
      # controller defines them; Rails 404s the ones it does not.
      let(:posts) do
        bare_class("posts").tap do |klass|
          klass.define_singleton_method(:action_methods) { Set.new(%w[index show]) }
        end
      end
      let(:post_routes) do
        [{ controller: "posts", action: "index", verb: "get", path: "/posts" },
         { controller: "posts", action: "create", verb: "post", path: "/posts" },
         { controller: "posts", action: "show", verb: "get", path: "/posts/{id}" },
         { controller: "posts", action: "update", verb: "patch", path: "/posts/{id}" }]
      end
      let(:found) { described_class.entries(controllers: [posts], routes: post_routes) }

      it "labels the entry rather than dropping it" do
        expect(found.map { |e| [e.action, e.missing_action?] }).to eq(
          [["index", false], ["create", true], ["show", false], ["update", true]]
        )
      end

      it "leaves it out of the strict count" do
        expect(described_class.summary(found)).to include(uncovered: 2, uncovered_with_body: 0, missing_actions: 2)
      end

      it "says so in the report instead of flagging a body" do
        report = described_class.format(found)
        expect(report).to match(%r{POST\s+/posts\s+create\s+no contract — action not found$})
        expect(report).not_to include("ACCEPTS A BODY")
        expect(report).to include("4 routed actions: 0 enforced, 0 lazy, 0 in monitor mode, 2 without a contract, " \
                                  "2 not found (Rails 404s them)")
        expect(report).to include("0 of those accept a request body")
      end

      it "still counts the action once the controller defines it" do
        posts.define_singleton_method(:action_methods) { Set.new(%w[index show create update]) }
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(2)
      end

      it "assumes the action exists when the controller cannot say" do
        expect(entries.none?(&:missing_action?)).to be(true)
      end

      # A duck listing Symbols once marked EVERY action missing, and strict
      # passed everything.
      it "normalises an action list of Symbols" do
        posts.define_singleton_method(:action_methods) { Set.new(%i[index show create update]) }
        expect(found.none?(&:missing_action?)).to be(true)
      end

      # The README quotes the singular form.
      it "says it, not them, for a single missing action" do
        posts.define_singleton_method(:action_methods) { Set.new(%w[index show update]) }
        expect(described_class.format(found)).to include("3 without a contract, 1 not found (Rails 404s it)")
      end

      it "reads the action list once per controller, however many routes it has" do
        allow(posts).to receive(:action_methods).and_call_original
        found
        expect(posts).to have_received(:action_methods).once
      end

      context "when a contract is left on it" do
        let(:covered) do
          controller_class("posts") { permit_params(:create) { required :title, :string } }.tap do |klass|
            klass.define_singleton_method(:action_methods) { Set.new(%w[index show]) }
          end
        end
        let(:found) { described_class.entries(controllers: [covered], routes: post_routes) }

        # A contract left on an action that no longer exists guards nothing, so
        # it must not read as coverage: the buckets stay disjoint and add up.
        it "counts it only as missing" do
          expect(described_class.summary(found)).to include(actions: 4, enforced: 0, monitored: 0, uncovered: 2,
                                                            unguarded_models: 0, missing_actions: 2)
        end

        it "shows the mode and that the action is not found" do
          expect(described_class.format(found))
            .to match(%r{POST\s+/posts\s+create\s+lazy  action not found$})
        end

        # Out of every bucket, it would otherwise vanish from the report's
        # conclusions — and a routed action Rails 404s is exactly the renamed
        # or deleted one the stale list exists for.
        it "lists the contract as stale" do
          expect(described_class.stale(controllers: [covered], routes: post_routes)).to eq("posts" => ["create"])
        end
      end
    end

    # Rails dispatches more than action_methods: an inherited method, an
    # `action_missing` handler, and a template with no method behind it all
    # run with the body parsed. Only an action none of them answers 404s.
    context "with a real ActionController" do
      around do |example|
        Dir.mktmpdir do |views|
          FileUtils.mkdir_p(File.join(views, "audit_pages"))
          File.write(File.join(views, "audit_pages", "preview.html.erb"), "preview")
          @views = views
          example.run
        end
      end

      let(:pages) do
        views = @views
        stub_const("AuditPagesController", Class.new(ActionController::Base) do
          prepend_view_path views

          def create
            head :created
          end
        end)
      end
      let(:child) { stub_const("AuditChildPagesController", Class.new(pages)) }
      let(:catch_all) do
        stub_const("AuditCatchAllController", Class.new(ActionController::Base) do
          def action_missing(_name, *)
            head :ok
          end
        end)
      end

      def missing?(controller, action)
        route = { controller: controller.controller_path, action: action, verb: "post", path: "/x" }
        described_class.entries(controllers: [controller], routes: [route]).first.missing_action?
      end

      it "finds an action inherited from a parent controller" do
        expect(missing?(child, "create")).to be(false)
      end

      it "finds every action of a controller that defines action_missing" do
        expect(missing?(catch_all, "anything")).to be(false)
      end

      it "finds a template-only action, which renders implicitly" do
        expect(missing?(pages, "preview")).to be(false)
        expect(missing?(child, "preview")).to be(false)
      end

      it "reports an action with no method, no action_missing and no template" do
        expect(missing?(pages, "destroy")).to be(true)
      end

      it "reports a missing action on an API controller, which has no template fallback" do
        api = stub_const("AuditApiThingsController", Class.new(ActionController::API) do
          def index
            head :ok
          end
        end)
        expect([missing?(api, "index"), missing?(api, "create")]).to eq([false, true])
      end

      # A bare Metal controller without AbstractController::Callbacks has no
      # before_action, so a monitor-mode rule never emits. permit_params only
      # sees Permittable.mode as it is at class load; an initializer may set
      # it afterwards, so the audit judges by the mode as it is now.
      context "with a Metal controller that cannot run a before_action" do
        def metal_hook(**options)
          stub_const("AuditMetalHookController", Class.new(ActionController::Metal) do
            include ActionController::Head
            include ActionController::StrongParameters
            include Permittable

            def self.controller_path = "audit_metal_hook"
            permit_params(:create, **options) { required :name, :string }
            def create = head(:accepted)
          end)
        end

        let(:hook_route) { { controller: "audit_metal_hook", action: "create", verb: "post", path: "/hook" } }

        def audited(controller)
          described_class.entries(controllers: [controller], routes: [hook_route]).first
        end

        after { Permittable.mode = :enforce }

        it "reports an app-wide monitor mode set after the class loaded as not covered" do
          controller = metal_hook
          Permittable.mode = :monitor
          entry = audited(controller)
          expect(entry).not_to be_covered
          expect(entry).to be_inert
          expect(described_class.summary([entry])).to include(monitored: 0, uncovered: 1, uncovered_with_body: 1)
          expect(described_class.format([entry]))
            .to match(%r{POST\s+/hook\s+create\s+no contract — contract cannot run: .*Callbacks.* — ACCEPTS A BODY})
        end

        it "loads, and audits as not covered, a rule with no mode when the app-wide monitor mode was set before it loaded" do
          Permittable.mode = :monitor
          controller = metal_hook
          expect(audited(controller)).to have_attributes(covered?: false, inert?: true)
        end

        # The gem registers its before_action at `permit_params`, so callbacks
        # included after it leave the rule without one.
        it "reports as not covered a rule declared before AbstractController::Callbacks was included" do
          controller = stub_const("AuditMetalLateController", Class.new(ActionController::Metal) do
            include ActionController::Head
            include ActionController::StrongParameters
            include Permittable

            def self.controller_path = "audit_metal_hook"
            permit_params(:create) { required :name, :string }
            include AbstractController::Callbacks
          end)
          expect(controller).to respond_to(:before_action)
          Permittable.mode = :monitor
          expect(audited(controller)).to have_attributes(covered?: false, inert?: true)
        end

        it "still covers the same rule while the app-wide mode is enforce" do
          expect(audited(metal_hook)).to be_covered
        end

        it "still covers a rule that declares mode: :enforce under an app-wide monitor mode" do
          controller = metal_hook(mode: :enforce)
          Permittable.mode = :monitor
          expect(audited(controller)).to have_attributes(covered?: true, mode: :enforce)
        end

        it "leaves a Metal controller that has the callbacks covered" do
          stub_const("AuditMetalCallbacksController", Class.new(ActionController::Metal) do
            include AbstractController::Callbacks
            include ActionController::Head
            include Permittable

            def self.controller_path = "audit_metal_hook"
            permit_params(:create) { required :name, :string }
          end)
          Permittable.mode = :monitor
          expect(audited(AuditMetalCallbacksController)).to have_attributes(covered?: true, mode: :monitor)
        end
      end

      # `skip_before_action :enforce_params_contract` removes the callback an
      # enforce: true or monitor-mode rule validates from, so the request is
      # never checked. Every verdict is compared with a REAL request.
      context "with enforce_params_contract skipped" do
        # `reads:` makes the action read permitted_params, as a lazy rule needs.
        def declare(parent = ActionController::Base, reads: false, **rule, &after_rule)
          Class.new(parent) do
            include Permittable unless self < Permittable

            def self.controller_path = "audit_skip"
            permit_params(:create, :update, **rule) { optional :n, :integer } if rule.any?
            class_eval(&after_rule) if after_rule
            %i[create update].each do |name|
              define_method(name) { render(json: reads ? permitted_params(name).to_h : { ok: 1 }) }
            end
          end
        end

        def verdict(controller, action = :create)
          route = { controller: "audit_skip", action: action.to_s, verb: "post", path: "/skip" }
          entry = described_class.entries(controllers: [controller], routes: [route]).first
          status = IntegrationHarness.dispatch(controller, action, method: "POST", json: { bogus: 1 }).status
          [entry, status]
        end

        # [audit covered?, real status] for create and update: 422 means the
        # request was checked, 200 that it ran unchecked.
        def both(controller)
          %i[create update].map { |action| verdict(controller, action).then { |entry, status| [entry.covered?, status] } }
        end

        def metal_base
          Class.new(ActionController::Metal) do
            include AbstractController::Callbacks
            include ActionController::Rescue
            include AbstractController::Rendering
            include ActionController::Rendering
            include ActionController::Renderers::All
            include ActionController::StrongParameters
          end
        end

        after { Permittable.mode = :enforce }

        it "audits an unskipped enforce: true rule as covered, and the request is rejected (control)" do
          entry, status = verdict(declare(enforce: true, unknown: :error))
          expect([entry.covered?, entry.inert?, status]).to eq([true, false, 422])
        end

        it "audits a skip with no options as uncovered, with the reason and the body warning" do
          controller = declare(enforce: true, unknown: :error) { skip_before_action :enforce_params_contract }
          entry, status = verdict(controller)
          expect([entry.covered?, entry.inert?, status]).to eq([false, true, 200])
          expect(described_class.summary([entry])).to include(enforced: 0, uncovered: 1, uncovered_with_body: 1)
          expect(described_class.format([entry]))
            .to match(%r{POST\s+/skip\s+create\s+no contract — request not checked before the action: .*skip_before_action.* — ACCEPTS})
        end

        # An action that reads permitted_params validates lazily, so the request
        # IS checked with the callback gone, just not before the action runs.
        # The verdict stays uncovered (enforce: true promises the earlier
        # check), and the note must be true whether or not the action reads.
        describe "when the action reads permitted_params" do
          let(:note) do
            Regexp.new("no contract — request not checked before the action: .*skip_before_action.* " \
                       "\\(checked only if the action reads permitted_params\\) — ACCEPTS A BODY")
          end

          def invalid_events
            events = []
            subscriber = ActiveSupport::Notifications.subscribe("invalid_parameters.permittable") { |*args| events << args }
            yield
            events
          ensure
            ActiveSupport::Notifications.unsubscribe(subscriber)
          end

          { "a bare skip" => {}, "an only: skip" => { only: :create } }.each do |label, options|
            it "words an enforce: true rule under #{label} so it holds for the request that is checked" do
              controller = declare(reads: true, enforce: true, unknown: :error) do
                skip_before_action :enforce_params_contract, **options
              end
              entry, status = verdict(controller)
              expect([entry.covered?, entry.inert, status]).to eq([false, :skipped, 422])
              expect(described_class.format([entry])).to match(note)
              expect(described_class.summary([entry])).to include(uncovered: 1, uncovered_with_body: 1)
            end

            it "words a monitor-mode rule under #{label} so it holds for the event that fires" do
              controller = declare(reads: true, mode: :monitor, unknown: :error) do
                skip_before_action :enforce_params_contract, **options
              end
              entry = status = nil
              events = invalid_events { entry, status = verdict(controller) }
              expect([entry.covered?, entry.inert, status]).to eq([false, :skipped, 200])
              expect(events).not_to be_empty
              expect(described_class.format([entry])).to match(note)
            end
          end

          it "words a conditional skip the same way" do
            controller = declare(reads: true, enforce: true, unknown: :error) do
              skip_before_action :enforce_params_contract, if: -> { true }
            end
            entry, status = verdict(controller)
            expect([entry.covered?, entry.inert, status]).to eq([false, :conditional, 422])
            expect(described_class.format([entry]))
              .to match(/may not be checked before the action: .*cannot evaluate.* \(checked only if the action reads permitted_params\)/)
          end

          # What the README tells a host: a lazy rule is not promised before the
          # action, so the skip takes nothing away from it.
          it "audits a lazy rule under the same skip as covered, and its request is rejected" do
            controller = declare(reads: true, unknown: :error) { skip_before_action :enforce_params_contract }
            entry, status = verdict(controller)
            expect([entry.covered?, status]).to eq([true, 422])
          end
        end

        it "keeps its helpers out of the module's public API" do
          expect(described_class.methods(false)).not_to include(:inert_reason, :skip_reason, :skip_effect, :never_registered?)
          expect(described_class).not_to respond_to(:inert?)
        end

        it "audits a skip on a Metal controller with Callbacks as uncovered" do
          controller = declare(metal_base, enforce: true, unknown: :error) { skip_before_action :enforce_params_contract }
          entry, status = verdict(controller)
          expect([entry.covered?, status]).to eq([false, 200])
        end

        it "audits a monitor-mode rule whose callback is skipped as uncovered, and a lazy rule as still covered" do
          monitored = declare(mode: :monitor, unknown: :error) { skip_before_action :enforce_params_contract }
          expect(verdict(monitored).first).to have_attributes(covered?: false, inert?: true)

          lazy = declare(reads: true, unknown: :error) { skip_before_action :enforce_params_contract }
          entry, status = verdict(lazy)
          expect([entry.covered?, status]).to eq([true, 422])
        end

        it "audits a subclass that skips what its parent declared as uncovered, and the parent as covered" do
          parent = declare(enforce: true, unknown: :error)
          child = Class.new(parent) { skip_before_action :enforce_params_contract }
          expect([verdict(parent).first.covered?, verdict(parent).last]).to eq([true, 422])
          entry, status = verdict(child)
          expect([entry.covered?, status]).to eq([false, 200])
        end

        # permit_params registers the callback once per class tree, so a child
        # declaring a rule under a parent that skipped it does not get it back.
        it "audits a child's new permit_params under a skipping parent as uncovered" do
          parent = declare(enforce: true, unknown: :error) { skip_before_action :enforce_params_contract }
          child = Class.new(parent) do
            permit_params(:create, enforce: true, unknown: :error) { optional :n, :integer }
          end
          entry, status = verdict(child)
          expect([entry.covered?, status]).to eq([false, 200])
        end

        it "audits a skip on a Metal child of a Metal parent as uncovered" do
          parent = declare(metal_base, enforce: true, unknown: :error)
          child = Class.new(parent) { skip_before_action :enforce_params_contract }
          entry, status = verdict(child)
          expect([entry.covered?, status]).to eq([false, 200])
        end

        it "audits a callback declared again after a skip as covered" do
          controller = declare(enforce: true, unknown: :error) do
            skip_before_action :enforce_params_contract
            before_action :enforce_params_contract
          end
          entry, status = verdict(controller)
          expect([entry.covered?, status]).to eq([true, 422])
        end

        # A skip with only:/except: leaves the callback in the chain, so the
        # audit asks per action, as Rails does; if:/unless: is a condition it
        # cannot evaluate, so every action it could reach is uncovered.
        describe "with a conditional skip" do
          let(:rule) { { enforce: true, unknown: :error } }

          {
            "only: a Symbol" => [{ only: :create }, [[false, 200], [true, 422]]],
            "only: a String" => [{ only: "create" }, [[false, 200], [true, 422]]],
            "only: an Array of Symbols and Strings" => [{ only: [:create, "other"] }, [[false, 200], [true, 422]]],
            "except: a Symbol" => [{ except: :create }, [[true, 422], [false, 200]]],
            "except: an Array of Strings" => [{ except: %w[create] }, [[true, 422], [false, 200]]],
            "only: and except: together" => [{ only: :create, except: :update }, [[false, 200], [true, 422]]]
          }.each do |label, (options, expected)|
            it "matches a real request per action for a skip with #{label}" do
              controller = declare(**rule) { skip_before_action :enforce_params_contract, **options }
              expect(both(controller)).to eq(expected)
            end
          end

          it "reports the skipped action with the skip's wording and the spared one as covered" do
            controller = declare(**rule) { skip_before_action :enforce_params_contract, only: :create }
            skipped, spared = %i[create update].map { |action| verdict(controller, action).first }
            expect(skipped).to have_attributes(covered?: false, inert: :skipped)
            expect(spared).to have_attributes(covered?: true, inert?: false)
            expect(described_class.summary([skipped])).to include(uncovered: 1, uncovered_with_body: 1)
            expect(described_class.summary([spared])).to include(enforced: 1, uncovered: 0)
          end

          it "reports every action of an if: skip as uncovered, with its own wording, though the request may be checked" do
            skipping = declare(**rule) { skip_before_action :enforce_params_contract, if: -> { true } }
            expect(both(skipping)).to eq([[false, 200], [false, 200]])
            entry = verdict(skipping).first
            expect(entry).to have_attributes(inert: :conditional)
            expect(described_class.format([entry]))
              .to match(/no contract — request may not be checked before the action: .*conditional.*cannot evaluate.* — ACCEPTS A BODY/)

            # The condition is false here, so the requests ARE checked: the audit is conservative.
            checked = declare(**rule) { skip_before_action :enforce_params_contract, unless: -> { true } }
            expect(both(checked)).to eq([[false, 422], [false, 422]])
          end

          it "reports an only: skip that also carries if: as skipped for the named action and conditional for the rest" do
            controller = declare(**rule) { skip_before_action :enforce_params_contract, only: :create, if: -> { false } }
            expect(verdict(controller, :create).first.inert).to eq(:skipped)
            expect(verdict(controller, :update).first.inert).to eq(:conditional)
          end

          it "reports a skip with only: on a Metal controller per action, whatever the include order" do
            before = declare(metal_base, **rule) { skip_before_action :enforce_params_contract, only: :create }
            expect(both(before)).to eq([[false, 200], [true, 422]])

            options = rule
            [%i[callbacks rescue permittable], %i[permittable callbacks rescue]].each do |order|
              metal = Class.new(ActionController::Metal) do
                include AbstractController::Rendering
                include ActionController::Rendering
                include ActionController::Renderers::All
                include ActionController::StrongParameters

                order.each do |name|
                  include({ callbacks: AbstractController::Callbacks, rescue: ActionController::Rescue,
                            permittable: Permittable }.fetch(name))
                end
                def self.controller_path = "audit_skip"
                permit_params(:create, :update, **options) { optional :n, :integer }
                skip_before_action :enforce_params_contract, only: :create
                %i[create update].each { |name| define_method(name) { render(json: { ok: 1 }) } }
              end
              expect(both(metal)).to eq([[false, 200], [true, 422]])
            end
          end

          it "keeps the parent covered when a subclass skips with only:" do
            parent = declare(**rule)
            child = Class.new(parent) { skip_before_action :enforce_params_contract, only: :create }
            expect([both(parent), both(child)]).to eq([[[true, 422], [true, 422]], [[false, 200], [true, 422]]])
          end

          it "applies a parent's only: skip to its subclass, and a subclass's own skip adds to it" do
            parent = declare(**rule) { skip_before_action :enforce_params_contract, only: :create }
            child = Class.new(parent)
            grandchild = Class.new(child) { skip_before_action :enforce_params_contract, only: :update }
            expect([both(parent), both(child), both(grandchild)])
              .to eq([[[false, 200], [true, 422]], [[false, 200], [true, 422]], [[false, 200], [false, 200]]])
          end

          it "keeps every skip of several in a row" do
            controller = declare(**rule) do
              skip_before_action :enforce_params_contract, only: :create
              skip_before_action :enforce_params_contract, only: :update
            end
            expect(both(controller)).to eq([[false, 200], [false, 200]])
          end

          it "covers the action again when the callback is declared again after a conditional skip" do
            controller = declare(**rule) do
              skip_before_action :enforce_params_contract, only: :create
              before_action :enforce_params_contract
            end
            expect(both(controller)).to eq([[true, 422], [true, 422]])
          end

          it "audits a monitor-mode rule with an only: skip per action" do
            controller = declare(mode: :monitor, unknown: :error) { skip_before_action :enforce_params_contract, only: :create }
            skipped, spared = %i[create update].map { |action| verdict(controller, action).first }
            expect(skipped).to have_attributes(covered?: false, inert: :skipped)
            expect(spared).to have_attributes(covered?: true, mode: :monitor)
          end

          # Rails deletes only:/except: from, and adds :if to, a Hash passed as
          # the last positional argument, so the record must be read from a copy.
          it "reads a positional options Hash the way a real request sees it, with only:" do
            controller = declare(**rule) { skip_before_action :enforce_params_contract, { only: :create } }
            expect(both(controller)).to eq([[false, 200], [true, 422]])
          end

          it "reads a positional options Hash the way a real request sees it, with except:" do
            controller = declare(**rule) { skip_before_action :enforce_params_contract, { except: :create } }
            expect(both(controller)).to eq([[true, 422], [false, 200]])
          end

          # The audit applies a record while the callback in the chain is the
          # very object the skip left there. If Rails ever copies callbacks when
          # other ones are declared, this fails on that Rails: see SkipRecorder.
          it "keeps a skip's verdict after unrelated callbacks are declared" do
            controller = declare(**rule) do
              skip_before_action :enforce_params_contract, only: :create
              before_action :other
              skip_before_action :other2, raise: false
              prepend_before_action :other
              around_action ->(_controller, block) { block.call }
              after_action :other
              def other = nil
            end
            expect(both(controller)).to eq([[false, 200], [true, 422]])
          end

          it "does not change what skip_before_action does for other callbacks, raise: false, or inherited calls" do
            controller = declare(**rule) do
              before_action :other
              skip_before_action :other, only: :create
              skip_before_action :missing, raise: false
              skip_before_action :enforce_params_contract, only: :create, raise: false
              def other = nil
            end
            expect(both(controller)).to eq([[false, 200], [true, 422]])
            expect(controller._process_action_callbacks.map(&:filter)).to include(:other)
            expect { Class.new(controller) { skip_before_action :nope } }.to raise_error(ArgumentError, /nope/)
          end

          it "works on an ActionController::API controller" do
            controller = declare(ActionController::API, **rule) { skip_before_action :enforce_params_contract, only: :create }
            expect(both(controller)).to eq([[false, 200], [true, 422]])
          end

          # Rails rebuilds the callback of the classes already below the one that
          # skips, each with its own new object.
          it "applies a parent's skip to a subclass defined before the skip" do
            parent = declare(**rule)
            child = Class.new(parent)
            parent.skip_before_action :enforce_params_contract, only: :create
            expect([both(parent), both(child)]).to eq([[[false, 200], [true, 422]]] * 2)
          end

          # Rails refuses to skip a callback that does not exist yet, so a
          # Permittable-before-Callbacks Metal controller can only do it with
          # raise: false, which skips nothing: the callback is then registered
          # at permit_params and runs for every action.
          it "covers a Metal controller whose skip came before the gem registered its callback" do
            metal = Class.new(ActionController::Metal) do
              include AbstractController::Rendering
              include ActionController::Rendering
              include ActionController::Renderers::All
              include ActionController::StrongParameters
              include Permittable
              include AbstractController::Callbacks
              include ActionController::Rescue

              def self.controller_path = "audit_skip"
              skip_before_action :enforce_params_contract, only: :create, raise: false
              permit_params(:create, :update, enforce: true, unknown: :error) { optional :n, :integer }
              %i[create update].each { |name| define_method(name) { render(json: { ok: 1 }) } }
            end
            expect(both(metal)).to eq([[true, 422], [true, 422]])
          end

          # An ancestor that never included Permittable has no recorder, so its
          # raise: false skip (nothing to skip on it) is rewritten into the
          # subclass's callback by Rails, with nothing recorded.
          it "cannot see a skip made on an ancestor that never included Permittable" do
            ancestor = Class.new(ActionController::Base)
            controller = declare(ancestor, **rule)
            ancestor.skip_before_action :enforce_params_contract, only: :create, raise: false
            expect(both(controller)).to eq([[true, 200], [true, 422]])
          end

          # Not seen: the skip never went through skip_before_action, so there is
          # no record of its condition and the callback is simply in the chain.
          it "cannot see a conditional skip made with skip_callback directly, but sees a bare one" do
            conditional = declare(**rule) { skip_callback(:process_action, :before, :enforce_params_contract, if: -> { true }) }
            expect(both(conditional)).to eq([[true, 200], [true, 200]])

            bare = declare(**rule) { skip_callback(:process_action, :before, :enforce_params_contract) }
            expect(both(bare)).to eq([[false, 200], [false, 200]])
          end
        end

        it "keeps the verdicts of monitor-mode and unknown: :log / :ignore rules when nothing is skipped" do
          Permittable.mode = :monitor
          expect(verdict(declare(unknown: :error)).first).to have_attributes(covered?: true, inert?: false, mode: :monitor)
          Permittable.mode = :enforce
          %i[log ignore].each do |unknown|
            expect(verdict(declare(enforce: true, unknown: unknown)).first).to have_attributes(covered?: true, inert?: false)
          end
        end
      end

      # A via: :all route is five entries for one action; Rails need only be
      # asked once.
      it "asks Rails's resolver once per action, not once per verb" do
        allow(catch_all).to receive(:new).and_call_original
        verb_routes = %w[get post put patch delete].map do |verb|
          { controller: catch_all.controller_path, action: "anything", verb: verb, path: "/x" }
        end
        described_class.entries(controllers: [catch_all], routes: verb_routes)
        expect(catch_all).to have_received(:new).once
      end

      it "assumes the action exists when Rails's resolver cannot be asked" do
        unbuildable = stub_const("AuditUnbuildableController", Class.new(ActionController::Base) do
          def initialize(*) # rubocop:disable Lint/MissingSuper -- raising is the point
            raise ArgumentError, "needs collaborators"
          end
        end)
        expect(missing?(unbuildable, "create")).to be(false)
      end
    end
  end

  # ActionController::Metal.descendants holds loaded classes only, and a
  # framework controller (Rails::HealthController behind /up) is autoloaded.
  describe ".rails_controllers" do
    # A fresh constant per example: a loaded class stays in `descendants` for
    # the rest of the process, so a shared one would be found by the next
    # example whether or not a route named it.
    let(:constant) { "AuditAutoloaded#{SecureRandom.hex(4)}Controller" }
    let(:autoloaded_route) { { controller: constant.delete_suffix("Controller").underscore, action: "show", verb: "get", path: "/up" } }

    around do |example|
      Dir.mktmpdir do |dir|
        file = File.join(dir, "autoloaded.rb")
        File.write(file, "class #{constant} < ActionController::Metal; end\n")
        Object.autoload(constant.to_sym, file)
        example.run
      ensure
        Object.send(:remove_const, constant) if Object.const_defined?(constant, false)
      end
    end

    it "leaves out an autoloaded controller no route names, as descendants does" do
      expect(described_class.rails_controllers.map(&:name)).not_to include(constant)
    end

    it "loads and includes an autoloaded controller a route names, and gives it a row in the audit" do
      controllers = described_class.rails_controllers([autoloaded_route])
      expect(controllers.map(&:name)).to include(constant)
      expect(described_class.entries(controllers: controllers, routes: [autoloaded_route]).map(&:action)).to eq(["show"])
    end

    it "does not raise for a route whose controller constant is missing or is not a controller" do
      routes = [{ controller: "no_such_thing", action: "index" }, { controller: "audit_not_a_controller", action: "index" },
                { controller: "", action: "index" }, { controller: "rack/utils", action: "index" }]
      stub_const("AuditNotAControllerController", Class.new)
      expect { described_class.rails_controllers(routes) }.not_to raise_error
      expect(described_class.rails_controllers(routes).map(&:name)).not_to include("AuditNotAControllerController")
    end
  end

  describe ".stale" do
    it "finds contracts declared for actions no route reaches" do
      expect(described_class.stale(controllers: [users], routes: routes)).to eq({})

      renamed = controller_class("users") do
        permit_params(:create) { required :a, :string }
        permit_params(:archive) { required :b, :string }
      end
      expect(described_class.stale(controllers: [renamed], routes: routes)).to eq("users" => ["archive"])
    end

    # permittable_contracts is a class_attribute, so a subclass carries every
    # rule its parent declared. Judged one class at a time, a shared base
    # (routed to nothing) and each subclass routed to a different slice of
    # its actions all read as stale.
    context "when subclasses inherit the contract" do
      def subclass(parent, name)
        Class.new(parent).tap { |klass| klass.define_singleton_method(:controller_path) { name } }
      end

      let(:base) do
        controller_class("api/base") do
          permit_params(:create) { required :a, :string }
          permit_params(:update) { required :b, :string }
        end
      end
      let(:accounts) { subclass(base, "api/accounts") }
      let(:posts) { subclass(base, "api/posts") }
      let(:split_routes) do
        [{ controller: "api/accounts", action: "create", verb: "post", path: "/accounts" },
         { controller: "api/posts", action: "update", verb: "patch", path: "/posts/{id}" }]
      end

      it "does not report a shared base whose subclass routes the action" do
        shared = controller_class("api/base") { permit_params(:create) { required :a, :string } }
        child = subclass(shared, "api/users")
        users_routes = [{ controller: "api/users", action: "create", verb: "post", path: "/users" }]
        expect(described_class.stale(controllers: [shared, child], routes: users_routes)).to eq({})
      end

      it "counts an action as reached when any controller carrying the contract routes it" do
        expect(described_class.stale(controllers: [base, accounts, posts], routes: split_routes)).to eq({})
      end

      # Not under every subclass too, and not dropped because no subclass
      # declared it: an inherited rule nothing routes is still stale.
      it "reports a contract no carrier routes once, under the class that declared it" do
        expect(described_class.stale(controllers: [base, accounts], routes: split_routes.first(1)))
          .to eq("api/base" => ["update"])
      end

      it "counts the base's own routes when it is routed as well as subclassed" do
        routed_base = [split_routes.first, { controller: "api/base", action: "update", verb: "patch", path: "/base/{id}" }]
        expect(described_class.stale(controllers: [base, accounts], routes: routed_base)).to eq({})
      end

      # Inheritance runs one way: a request to the parent never resolves
      # through a rule only its subclass declared.
      it "does not let a parent's routes keep a subclass's own contract alive" do
        posts.permit_params(:archive) { required :c, :string }
        parent_archive = split_routes + [{ controller: "api/base", action: "archive", verb: "post", path: "/base" }]
        expect(described_class.stale(controllers: [base, accounts, posts], routes: parent_archive))
          .to eq("api/posts" => ["archive"])
      end

      it "still treats a route the carrier would 404 as no route" do
        accounts.define_singleton_method(:action_methods) { Set.new(%w[index]) }
        expect(described_class.stale(controllers: [base, accounts, posts], routes: split_routes))
          .to eq("api/base" => ["create"])
      end

      # The declaring class carries its rule whether or not it was passed, so
      # a report naming it never contradicts its own routes.
      it "judges an inherited contract by its declaring class even when only a subclass is passed" do
        routed_base = [split_routes.first, { controller: "api/base", action: "update", verb: "patch", path: "/base/{id}" }]
        expect(described_class.stale(controllers: [accounts], routes: routed_base)).to eq({})
        expect(described_class.stale(controllers: [accounts], routes: split_routes.first(1)))
          .to eq("api/base" => ["update"])
      end
    end
  end

  # An enforce-mode rule without `enforce: true` is checked only when the
  # action reads permitted_params, so the table must not call it enforced. It
  # still counts as covered: [strict] fails on uncovered_with_body alone.
  describe "a lazy rule" do
    let(:lazy) do
      controller_class("posts") { permit_params(:create, root: :post, model: nil) { required :title, :string } }
    end
    let(:eager) do
      controller_class("posts") { permit_params(:create, root: :post, model: nil, enforce: true) { required :title, :string } }
    end
    let(:routes) { [{ controller: "posts", action: "create", verb: "post", path: "/posts" }] }

    def audit(controller) = described_class.entries(controllers: [controller], routes: routes)

    it "reads lazy, with the note, and is counted apart from enforced" do
      found = audit(lazy)
      expect(found.first.lazy?).to be(true)
      expect(described_class.format(found)).to match(%r{POST\s+/posts\s+create\s+lazy — checked only if the action reads permitted_params$})
      expect(described_class.format(found)).to include("1 routed action: 0 enforced, 1 lazy, 0 in monitor mode, 0 without a contract")
      expect(described_class.summary(found)).to include(enforced: 0, lazy: 1)
    end

    it "stays covered for [strict]: no body gap is counted" do
      expect(described_class.summary(audit(lazy))).to include(uncovered: 0, uncovered_with_body: 0)
    end

    it "leaves an enforce: true rule reading enforce" do
      found = audit(eager)
      expect(found.first.lazy?).to be(false)
      expect(described_class.format(found)).to match(%r{POST\s+/posts\s+create\s+enforce$})
      expect(described_class.summary(found)).to include(enforced: 1, lazy: 0)
    end

    it "reads a monitor rule as monitor, not lazy, with or without enforce: true" do
      monitored = controller_class("posts") do
        permit_params(:create, root: :post, model: nil, enforce: true, mode: :monitor) { required :title, :string }
      end
      expect(described_class.summary(audit(monitored))).to include(enforced: 0, lazy: 0, monitored: 1)
    end
  end

  describe ".summary" do
    it "counts coverage, with the body-accepting gap called out separately" do
      expect(described_class.summary(entries)).to eq(
        actions: 5, enforced: 1, lazy: 0, monitored: 1, uncovered: 3, uncovered_with_body: 2, unguarded_models: 2,
        missing_actions: 0
      )
    end

    # rails_routes expands `scope "(:locale)"` into one descriptor per URL,
    # each tagged with the route it came from. The table lists both — each is
    # a real URL — but they are one route, and one unguarded POST must not
    # count as two.
    it "counts the paths expanded from one route once" do
      sourced = routes.each_with_index.map { |route, index| route.merge(route: index) }
      localized = sourced + [{ controller: "users", action: "create", verb: "post", path: "/{locale}/users", route: 1 },
                             { controller: "legacy", action: "create", verb: "post", path: "/{locale}/legacy", route: 4 }]
      expanded = described_class.entries(controllers: [users, bare_class("legacy")], routes: localized)
      expect(expanded.length).to eq(7)
      expect(described_class.summary(expanded)).to eq(described_class.summary(entries))
    end

    # Two routes to the same action are two ways in, not one: each unguarded
    # POST is its own gap, and `[strict]` must count both. A hand-built
    # descriptor with no `route:` is its own route.
    it "counts distinct routes to the same action separately" do
      admin = routes + [{ controller: "legacy", action: "create", verb: "post", path: "/admin/legacy" }]
      counts = described_class.summary(described_class.entries(controllers: [users, bare_class("legacy")],
                                                               routes: admin))
      expect(counts).to include(actions: 6, uncovered: 4, uncovered_with_body: 3)
    end

    # `route:` is a position within ONE rails_routes call, so two lists
    # concatenated (an app plus a mounted engine) reuse the same small
    # integers. Route 0 of one controller is not route 0 of another.
    it "keeps a reused route index on different controllers apart" do
      app = [{ controller: "legacy", action: "create", verb: "post", path: "/legacy", route: 0 }]
      engine = [{ controller: "imports", action: "create", verb: "post", path: "/imports", route: 0 }]
      found = described_class.entries(controllers: [bare_class("legacy"), bare_class("imports")],
                                      routes: app + engine)
      expect(described_class.summary(found)).to include(actions: 2, uncovered_with_body: 2)
    end

    it "tells a route's expanded paths from a second route, reading a real route set" do
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw do
        scope("(:locale)") { post "legacy", to: "legacy#create" }
        post "admin/legacy", to: "legacy#create"
      end
      descriptors = Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      found = described_class.entries(controllers: [bare_class("legacy")], routes: descriptors)
      expect(found.map(&:path)).to contain_exactly("/legacy", "/{locale}/legacy", "/admin/legacy")
      expect(described_class.summary(found)).to include(actions: 2, uncovered_with_body: 2)
    end
  end

  describe ".format" do
    it "renders a grouped table, the summary, and any stale contracts" do
      report = described_class.format(entries, stale: { "users" => ["archive"] })
      expect(report).to include("users")
      expect(report).to include("POST   /users")
      expect(report).to include("create")
      expect(report).to include("no contract")
      expect(report).to include("monitor")
      expect(report).to include("3 without a contract")
      expect(report).to include("2 of those accept a request body")
      expect(report).to include("users#archive")
    end

    # The summary counts routes, the table lists rows; when the two differ,
    # the report gives both numbers and names each.
    it "says how many rows the table lists when one route expands to several" do
      sourced = routes.each_with_index.map { |route, index| route.merge(route: index) }
      localized = sourced + [{ controller: "legacy", action: "create", verb: "post", path: "/{locale}/legacy", route: 4 }]
      expanded = described_class.entries(controllers: [users, bare_class("legacy")], routes: localized)
      report = described_class.format(expanded)
      expect(report).to include("5 routed actions in 6 rows: ")
      expect(described_class.format(entries)).to include("5 routed actions: ")
    end

    # A row is a verb on a path, not a path: PATCH and PUT on the two locale
    # variants are four rows over two distinct paths, so the number printed
    # must be labelled as rows.
    it "counts rows, not distinct paths, when a route answers several verbs" do
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw { scope("(:locale)") { resources :posts, only: :update } }
      descriptors = Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      found = described_class.entries(controllers: [bare_class("posts")], routes: descriptors)
      expect(found.map(&:path).uniq.length).to eq(2)
      expect(described_class.format(found)).to include("2 routed actions in 4 rows: ")
    end

    # The README quotes the plural lines; a count of one must not read as
    # "1 of those accept".
    it "agrees in number when a summary count is one" do
      one = controller_class("users") { permit_params(:create, model: nil) { required :name, :string } }
      report = described_class.format(described_class.entries(controllers: [one], routes: routes.first(3)))
      expect(report).to include("\n  1 of those accepts a request body — untrusted input reaches the action unchecked\n")
      expect(report).to include("\n  1 covered action declares no model:, so no schema-drift guard runs for it\n")
      expect(described_class.format(entries))
        .to include("\n  2 covered actions declare no model:, so no schema-drift guard runs for them\n")
    end

    it "says so plainly when there is nothing to report" do
      expect(described_class.format([], stale: {}, unmatched: [])).to eq("Permittable audit: no routed actions to report.\n")
    end

    # No routed action is exactly when a contract nothing reaches, or an
    # ignore entry naming nothing, most needs saying: every route was renamed,
    # or the app's surface is somewhere the route set does not show.
    it "still lists stale contracts and unmatched ignore entries when no action is routed" do
      report = described_class.format([], stale: { "orders" => ["create"] }, unmatched: ["ordrs"])
      expect(report).to start_with("Permittable audit: no routed actions to report.\n")
      expect(report).to include("no route reaches or Rails would 404 (renamed or deleted?):\n  orders#create")
      expect(report).to include("entries that match no routed action (a typo, or a route since removed?):\n  ordrs")
    end
  end

  # Endpoints that are not the app's to guard — ActiveStorage's direct
  # uploads, a catch-all 404 — leave the counts and [strict], but never the
  # report: each is listed in a section of its own, with the reason.
  describe "the ignore list" do
    after do
      Permittable.audit_ignore = nil
      Permittable.audit_ignore_outside_root = true
    end

    describe "Permittable.audit_ignore" do
      it "is empty until configured" do
        expect(Permittable.audit_ignore).to eq([])
      end

      it "takes controller paths as Rails names them, and controller#action" do
        Permittable.audit_ignore = %w[active_storage/direct_uploads application#not_found application#not_found]
        expect(Permittable.audit_ignore).to eq(%w[active_storage/direct_uploads application#not_found])
        expect(Permittable.audit_ignore).to be_frozen
      end

      # Frozen, so nothing joins the list without passing the writer's check.
      it "is added to with +=, not in place" do
        Permittable.audit_ignore = ["legacy"]
        expect { Permittable.audit_ignore << "webhooks" }.to raise_error(FrozenError)
        Permittable.audit_ignore += ["webhooks#receive"]
        expect(Permittable.audit_ignore).to eq(%w[legacy webhooks#receive])
        expect { Permittable.audit_ignore += ["Webhooks"] }.to raise_error(ArgumentError)
      end

      it "resets to empty when set to nil" do
        Permittable.audit_ignore = ["legacy"]
        Permittable.audit_ignore = nil
        expect(Permittable.audit_ignore).to eq([])
      end

      # The likeliest mistake is the class name for the path, which would
      # otherwise match nothing and ignore nothing.
      it "rejects a class name, naming the controller path it meant" do
        expect { Permittable.audit_ignore = ["ActiveStorage::DirectUploadsController"] }
          .to raise_error(ArgumentError, %r{did you mean "active_storage/direct_uploads"\?})
      end

      # A class named in an initializer autoloads it during boot, which
      # Zeitwerk refuses for a reloadable controller — so the path it is.
      it "rejects a controller class, naming its path" do
        klass = controller_class("legacy/invoices")
        expect { Permittable.audit_ignore = [klass] }
          .to raise_error(ArgumentError, %r{did you mean "legacy/invoices"\?})
      end

      it "rejects anything else, and keeps the list it had" do
        Permittable.audit_ignore = ["legacy"]
        [%r{\Aadmin/}, :application, " application", "/admin/users", "application#", "a#b#c", ""].each do |bad|
          expect { Permittable.audit_ignore = [bad] }.to raise_error(ArgumentError, /audit_ignore/)
        end
        expect(Permittable.audit_ignore).to eq(["legacy"])
      end
    end

    describe "Permittable.audit_ignore_outside_root" do
      it "is on by default" do
        expect(Permittable.audit_ignore_outside_root).to be(true)
      end

      it "takes only true or false" do
        Permittable.audit_ignore_outside_root = false
        expect(Permittable.audit_ignore_outside_root).to be(false)
        expect { Permittable.audit_ignore_outside_root = "no" }.to raise_error(ArgumentError, /true or false/)
      end
    end

    describe "a controller on the list" do
      let(:found) do
        described_class.entries(controllers: [users, bare_class("legacy")], routes: routes, ignore: ["legacy"])
      end

      it "marks every routed action of it ignored, and says why" do
        expect(found.select(&:ignored?).map { |e| [e.controller, e.action, e.ignored] })
          .to eq([["legacy", "create", :configured]])
        expect(found.reject(&:ignored?).map(&:controller).uniq).to eq(["users"])
      end

      it "leaves it out of the counts" do
        expect(described_class.summary(found))
          .to include(actions: 4, uncovered: 2, uncovered_with_body: 1, unguarded_models: 2)
      end

      it "reads Permittable.audit_ignore by default" do
        Permittable.audit_ignore = ["legacy"]
        defaulted = described_class.entries(controllers: [users, bare_class("legacy")], routes: routes)
        expect(defaulted.find { |e| e.controller == "legacy" }.ignored).to eq(:configured)
      end
    end

    # `match "*path", to: "application#not_found", via: :all` answers every
    # verb, so POST, PUT and PATCH read as accepting a body. Naming the action
    # ignores the catch-all and nothing else on ApplicationController.
    describe "a controller#action on the list" do
      let(:descriptors) do
        route_set = ActionDispatch::Routing::RouteSet.new
        route_set.draw do
          post "feedback", to: "application#feedback"
          match "*path", to: "application#not_found", via: :all
        end
        Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      end
      let(:found) do
        described_class.entries(controllers: [bare_class("application")], routes: descriptors,
                                ignore: ["application#not_found"])
      end

      it "ignores every verb of the catch-all, and only the catch-all" do
        expect(found.select(&:ignored?).map(&:action).uniq).to eq(["not_found"])
        expect(found.select(&:ignored?).map(&:verb)).to include("post", "put", "patch")
        expect(found.reject(&:ignored?).map { |e| [e.action, e.verb] }).to eq([%w[feedback post]])
      end

      # The rake task's [strict] fails on exactly this number.
      it "takes the catch-all out of the strict count" do
        unignored = described_class.entries(controllers: [bare_class("application")], routes: descriptors, ignore: [])
        expect(described_class.summary(unignored)[:uncovered_with_body]).to be > 1
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(1)
      end
    end

    it "passes [strict] when every gap left is an ignored one" do
      found = described_class.entries(controllers: [users, bare_class("legacy")], routes: routes,
                                      ignore: %w[legacy users#update])
      expect(found.count { |e| e.ignored? && e.body? && !e.covered? }).to eq(2)
      expect(described_class.summary(found)[:uncovered_with_body]).to eq(0)
    end

    describe "in the report" do
      let(:found) do
        hook_routes = %w[get post].map { |verb| { controller: "webhooks", action: "receive", verb: verb, path: "/hooks" } }
        described_class.entries(controllers: [users, bare_class("legacy"), bare_class("webhooks")],
                                routes: routes + hook_routes, ignore: %w[legacy webhooks#receive])
      end
      let(:report) { described_class.format(found, unmatched: []) }

      it "lists ignored actions in a section of their own, with their verbs and the reason" do
        expect(report).to include(<<~TEXT)

          Ignored by Permittable.audit_ignore (left out of the counts above):
            legacy#create     POST
            webhooks#receive  GET, POST
        TEXT
      end

      it "keeps them out of the table and the summary" do
        table = report.split("\n\n").first
        expect(table).not_to include("legacy")
        expect(table).not_to include("webhooks")
        expect(report).to include("4 routed actions: 1 enforced, 0 lazy, 1 in monitor mode, 2 without a contract")
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(1)
        expect(report).to match(/1 of those accepts? a request body/)
      end

      it "still reports when every routed action is ignored" do
        all = described_class.entries(controllers: [bare_class("legacy")], routes: routes, ignore: ["legacy"])
        expect(described_class.format(all, unmatched: [])).to include("0 routed actions", "legacy#create")
      end
    end

    # An entry that matches nothing does nothing, so a typo would leave the
    # gap it was meant to close — or, worse, read as closed. It is listed.
    describe "an entry that matches nothing" do
      it "is found by .unmatched_ignores" do
        expect(described_class.unmatched_ignores(entries, ignore: %w[legacy legacy#create legacy#craete leagcy]))
          .to eq(%w[legacy#craete leagcy])
      end

      it "counts a match among ignored entries too" do
        found = described_class.entries(controllers: [bare_class("legacy")], routes: routes, ignore: ["legacy"])
        expect(described_class.unmatched_ignores(found, ignore: %w[legacy legacy#create])).to eq([])
      end

      it "is listed in the report, from Permittable.audit_ignore by default" do
        Permittable.audit_ignore = %w[legacy users#craete]
        report = described_class.format(described_class.entries(controllers: [users, bare_class("legacy")],
                                                                routes: routes))
        expect(report).to include("\nPermittable.audit_ignore entries that match no routed action " \
                                  "(a typo, or a route since removed?):\n  users#craete\n")
      end

      it "does not fail [strict] on its own" do
        found = described_class.entries(controllers: [users], routes: routes.first(4), ignore: %w[users#update nope])
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(0)
      end
    end

    # Engines and gems — ActiveStorage, ActionMailbox, Rails's own rails/*
    # controllers — are not the app's to guard, so a controller whose source
    # is outside the app root is ignored by default. Located by the constant's
    # own definition, so these load real files.
    describe "controllers outside the app root" do
      around do |example|
        Dir.mktmpdir do |dir|
          @dir = dir
          @loaded = []
          example.run
        ensure
          @loaded.each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
        end
      end

      let(:root) { File.join(@dir, "app") }

      # A named controller defined by a real file at `relative` under the
      # tmpdir, so const_source_location has a definition site to report.
      def controller_file(relative, const, path)
        file = File.join(@dir, relative)
        FileUtils.mkdir_p(File.dirname(file))
        File.write(file, <<~RUBY)
          class #{const} < FakeController
            def self.controller_path = #{path.inspect}

            def create; end
          end
        RUBY
        load file
        @loaded << const
        Object.const_get(const)
      end

      let(:app_controller) do
        controller_file("app/app/controllers/audit_widgets_controller.rb", "AuditWidgetsController", "widgets")
      end
      let(:engine_controller) do
        controller_file("gems/uploader/app/controllers/audit_uploads_controller.rb", "AuditUploadsController",
                        "uploader/uploads")
      end
      let(:upload_routes) do
        [{ controller: "widgets", action: "create", verb: "post", path: "/widgets" },
         { controller: "uploader/uploads", action: "create", verb: "post", path: "/rails/uploads" }]
      end

      def ignored(found)
        found.to_h { |e| [e.controller, e.ignored] }
      end

      it "ignores a controller defined outside the root, and only that one" do
        found = described_class.entries(controllers: [app_controller, engine_controller], routes: upload_routes,
                                        ignore: [], root: root)
        expect(ignored(found)).to eq("widgets" => nil, "uploader/uploads" => :outside_root)
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(1)
      end

      it "lists it under its own reason in the report" do
        found = described_class.entries(controllers: [app_controller, engine_controller], routes: upload_routes,
                                        ignore: [], root: root)
        expect(described_class.format(found, unmatched: []))
          .to include("\nIgnored as outside the app root (set Permittable.audit_ignore_outside_root = false " \
                      "to audit them):\n  uploader/uploads#create  POST\n")
      end

      # bundler-cache on CI, and Docker images, install gems under the app's
      # own vendor/bundle — inside the root, and still not the app's code.
      it "ignores a gem installed inside the root" do
        gem_dir = File.join(root, "vendor", "bundle", "ruby", "3.2.0")
        vendored = controller_file("app/vendor/bundle/ruby/3.2.0/gems/uploader/app/controllers/audit_vendored_controller.rb",
                                   "AuditVendoredController", "uploader/uploads")
        allow(Gem).to receive(:path).and_return([gem_dir])
        found = described_class.entries(controllers: [vendored], routes: upload_routes.last(1), ignore: [], root: root)
        expect(ignored(found)).to eq("uploader/uploads" => :outside_root)
      end

      # A GEM_HOME set to the app, or above it, cannot tell a gem's file from
      # the app's; trusting it would ignore every controller and pass [strict].
      it "does not trust a gem directory that holds the root itself" do
        allow(Gem).to receive(:path).and_return([@dir, root])
        found = described_class.entries(controllers: [app_controller], routes: upload_routes.first(1), ignore: [],
                                        root: root)
        expect(ignored(found)).to eq("widgets" => nil)
      end

      it "names the configured reason when a controller is both, so its entry is not unmatched" do
        found = described_class.entries(controllers: [engine_controller], routes: upload_routes.last(1),
                                        ignore: ["uploader/uploads"], root: root)
        expect(ignored(found)).to eq("uploader/uploads" => :configured)
        expect(described_class.unmatched_ignores(found, ignore: ["uploader/uploads"])).to eq([])
      end

      # For a gate, a false alarm beats a missed endpoint.
      it "audits a controller whose source cannot be located" do
        found = described_class.entries(controllers: [bare_class("legacy")], routes: routes, ignore: [], root: root)
        expect(found.none?(&:ignored?)).to be(true)
      end

      it "falls back to the controller's own methods when its constant cannot be located" do
        anonymous = Class.new(FakeController) { def self.controller_path = "uploader/uploads" }
        # A location outside the root is the point, so not __FILE__/__LINE__.
        outside = File.join(@dir, "gems/uploader/anonymous.rb")
        anonymous.class_eval("def create; end", outside, 1) # rubocop:disable Style/EvalWithLocation
        found = described_class.entries(controllers: [anonymous], routes: upload_routes.last(1), ignore: [], root: root)
        expect(ignored(found)).to eq("uploader/uploads" => :outside_root)
      end

      it "takes the root from Rails.root by default" do
        app = root
        stub_const("Rails", Module.new.tap { |m| m.define_singleton_method(:root) { Pathname.new(app) } })
        expect(described_class.app_root).to eq(root)
        found = described_class.entries(controllers: [app_controller, engine_controller], routes: upload_routes)
        expect(ignored(found)).to eq("widgets" => nil, "uploader/uploads" => :outside_root)
      end

      it "audits everything when Permittable.audit_ignore_outside_root is off" do
        stub_const("Rails", Module.new.tap { |m| m.define_singleton_method(:root) { Pathname.new("/srv/app") } })
        Permittable.audit_ignore_outside_root = false
        expect(described_class.app_root).to be_nil
        found = described_class.entries(controllers: [engine_controller], routes: upload_routes.last(1))
        expect(found.none?(&:ignored?)).to be(true)
      end

      it "has no root, so ignores nothing as outside it, without Rails" do
        hide_const("Rails")
        expect(described_class.app_root).to be_nil
      end
    end
  end

  # An engine mounted in the app: its routes are the app's, so an unguarded
  # POST there is a gap, and a contract on its controller is not stale.
  describe "a mounted engine" do
    before(:all) do
      require "rails/engine"
    rescue LoadError
      skip "railties is not available in this bundle"
    end

    let(:engine) do
      klass = Class.new(Rails::Engine) { def self.find_root(_from) = Pathname.new(Dir.tmpdir) }
      stub_const("AuditBillingEngine", klass)
      klass.routes.draw do
        post "invoices", to: "billing/invoices#create"
        post "refunds", to: "billing/refunds#create"
      end
      klass
    end

    let(:descriptors) do
      mounted = engine
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw do
        post "widgets", to: "widgets#create"
        mount mounted => "/billing"
      end
      Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
    end

    let(:invoices) { controller_class("billing/invoices") { permit_params(:create) { required :amount, :integer } } }
    let(:controllers) { [invoices, bare_class("billing/refunds"), bare_class("widgets")] }

    it "counts the engine's unguarded POST as a gap" do
      found = described_class.entries(controllers: controllers, routes: descriptors)
      expect(found.map(&:path)).to contain_exactly("/widgets", "/billing/invoices", "/billing/refunds")
      expect(described_class.summary(found)).to include(actions: 3, enforced: 0, lazy: 1, uncovered: 2, uncovered_with_body: 2)
    end

    it "does not call a covered engine action stale" do
      expect(described_class.stale(controllers: controllers, routes: descriptors)).to eq({})
      expect(described_class.stale(controllers: controllers, routes: descriptors.first(1)))
        .to eq("billing/invoices" => ["create"])
    end

    # An engine route whose groups can all be absent answers no request for the
    # mount's own path (Rails: 404), so the audit has no row for it.
    it "has no row for the mount's own path when an engine route's groups can all be absent" do
      klass = Class.new(Rails::Engine) { def self.find_root(_from) = Pathname.new(Dir.tmpdir) }
      stub_const("AuditLocaleEngine", klass)
      klass.routes.draw { post "(:locale(/:region))", to: "home#create" }
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw { mount klass => "/" }

      expect(Rack::MockRequest.new(route_set).post("/").status).to eq(404)
      found = described_class.entries(controllers: [bare_class("home")],
                                      routes: Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set)))
      expect(found.map(&:path)).to contain_exactly("/{locale}", "/{locale}/{region}")
    end

    it "still ignores an engine controller defined outside the app root" do
      Dir.mktmpdir do |dir|
        file = File.join(dir, "gems", "billing", "refunds_controller.rb")
        FileUtils.mkdir_p(File.dirname(file))
        File.write(file, <<~RUBY)
          class AuditGemRefundsController < FakeController
            def self.controller_path = "billing/refunds"

            def create; end
          end
        RUBY
        load file
        gem_controller = AuditGemRefundsController
        found = described_class.entries(controllers: [gem_controller], routes: descriptors, ignore: [],
                                        root: File.join(dir, "app"))
        expect(found.map { |e| [e.path, e.ignored] }).to eq([["/billing/refunds", :outside_root]])
        expect(described_class.summary(found)[:uncovered_with_body]).to eq(0)
      ensure
        Object.send(:remove_const, :AuditGemRefundsController) if Object.const_defined?(:AuditGemRefundsController)
      end
    end
  end

  # A route with an `:action` segment answers whatever action the client
  # names. Rails fills the default `index` for the segment, so the route was
  # audited as index alone ("action not found") while POST /accounts/update
  # reached `update` with no contract and [strict] passed.
  describe "a route with a dynamic :action segment", :dynamic_segments do
    before do
      # Real, named controllers: the expansion reads the class a route's
      # `controller:` key names.
      stub_const("DynAccountsController", Class.new(ActionController::Base) do
        include Permittable

        permit_params(:update) { required :name, :string }
        def update = head(:ok)
        def destroy = head(:ok)
      end)
      stub_const("DynPlainController", Class.new(ActionController::Base) do
        def update = head(:ok)
        def create = head(:ok)
        def index = head(:ok)
      end)
    end

    def audit(&draw)
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw(&draw)
      routes = Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      described_class.entries(controllers: [DynAccountsController, DynPlainController], routes: routes, root: nil)
    end

    def rows(found)
      found.map { |entry| [entry.controller, entry.action, entry.verb, entry.path] }
    end

    it "audits every action of the controller, each under its own path" do
      found = audit { post "accounts/:action", controller: "dyn_accounts" }
      expect(rows(found)).to contain_exactly(
        ["dyn_accounts", "update", "post", "/accounts/update"],
        ["dyn_accounts", "destroy", "post", "/accounts/destroy"]
      )
    end

    it "reports each expanded action as covered, lazy or uncovered like an explicit route" do
      found = audit { post "accounts/:action", controller: "dyn_accounts" }.to_h { |e| [e.action, e] }
      expect(found["update"]).to be_lazy
      expect(found["destroy"]).not_to be_covered
      expect(described_class.summary(found.values)).to include(actions: 2, lazy: 1, uncovered_with_body: 1)
    end

    # `?` is not valid in an OpenAPI path template, and action_missing is a
    # handler, not an action a client can name.
    it "percent-encodes an action name in its path and leaves out action_missing" do
      stub_const("DynOddController", Class.new(ActionController::Base) do
        def admin? = head(:ok)
        def action_missing(_name) = head(:ok)
      end)
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw { post "odd/:action", controller: "dyn_odd" }
      routes = Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      expect(routes.map { |r| [r[:action], r[:path]] }).to eq([["admin?", "/odd/admin%3F"]])
    end

    it "does not count the gem's own public methods as actions" do
      found = audit { post "accounts/:action", controller: "dyn_accounts" }
      expect(found.map(&:action)).not_to include("permitted_params", "render_invalid_parameters")
    end

    it "reaches the default action and every action through an optional segment" do
      found = audit { post "plain(/:action)", controller: "dyn_plain" }
      expect(rows(found)).to contain_exactly(
        ["dyn_plain", "index", "post", "/plain"],
        ["dyn_plain", "index", "post", "/plain/index"],
        ["dyn_plain", "update", "post", "/plain/update"],
        ["dyn_plain", "create", "post", "/plain/create"]
      )
    end

    it "limits the expansion to what an action: constraint allows" do
      found = audit { post "plain/:action", controller: "dyn_plain", action: /update|index/ }
      expect(rows(found).map { |row| row[1] }).to contain_exactly("update", "index")
    end

    it "reaches no action when a constrained optional segment is left out" do
      found = audit { post "plain(/:action)", controller: "dyn_plain", action: /update/ }
      expect(rows(found)).to eq([["dyn_plain", "update", "post", "/plain/update"]])
    end

    it "leaves an action an earlier explicit route answers to that route" do
      found = audit do
        post "plain/update", to: "dyn_plain#create"
        post "plain/:action", controller: "dyn_plain"
      end
      expect(rows(found)).to include(["dyn_plain", "create", "post", "/plain/update"])
      expect(rows(found)).not_to include(["dyn_plain", "update", "post", "/plain/update"])
    end

    it "counts an uncovered body action reached only through the segment toward [strict]" do
      found = audit { post "plain/:action", controller: "dyn_plain" }
      expect(described_class.summary(found)[:uncovered_with_body]).to eq(3)
    end

    it "gives the export the literal paths, not an {action} template" do
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw { post "accounts/:action", controller: "dyn_accounts" }
      doc = Permittable::OpenAPI.document(controllers: [DynAccountsController],
                                          routes: Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set)))
      expect(doc["paths"].keys).to eq(["/accounts/update"])
      expect(doc["paths"]["/accounts/update"]).to have_key("post")
    end
  end

  # A `:controller` segment reaches whichever controller the client names, so
  # no row could be listed for it: the route was dropped, and a POST through
  # it reached an action with no contract while [strict] passed.
  describe "a route with a dynamic :controller segment", :dynamic_segments do
    def dynamic_audit(ignore: [], &draw)
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw(&draw)
      routes = Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
      [routes, described_class.entries(controllers: [], routes: routes, ignore: ignore, root: nil)]
    end

    it "is a visible row that says it is not audited" do
      _routes, found = dynamic_audit { match ":controller/:action/x", via: :post }
      expect(found.map { |entry| [entry.verb, entry.path] }).to eq([["post", "/{controller}/{action}/x"]])
      expect(described_class.format(found)).to include("dynamic :controller route — not audited, replace it with explicit routes")
    end

    it "counts a body verb toward the strict gap" do
      _routes, found = dynamic_audit { match ":controller/:action/x", via: :post }
      expect(described_class.summary(found)).to include(actions: 1, uncovered: 1, uncovered_with_body: 1)
    end

    it "lists a GET without counting it toward the strict gap" do
      _routes, found = dynamic_audit { get ":controller/:action/x" }
      expect(described_class.summary(found)).to include(actions: 1, uncovered: 1, uncovered_with_body: 0)
    end

    it "is left out of the counts by naming it in audit_ignore" do
      _routes, found = dynamic_audit(ignore: [Permittable::UNAUDITED_KEYS[:controller]]) { post ":controller/x", action: "go" }
      expect(described_class.summary(found)).to include(actions: 0, uncovered_with_body: 0)
      expect(described_class.format(found)).to include("Ignored by Permittable.audit_ignore")
    end

    it "stays out of the OpenAPI export" do
      routes, = dynamic_audit { post ":controller/:action/x" }
      expect(Permittable::OpenAPI.document(controllers: [], routes: routes)["paths"]).to eq({})
    end

    it "leaves an explicit route beside it as it was" do
      routes, = dynamic_audit do
        post "pings", to: "pings#create"
        post ":controller/:action/x"
      end
      expect(routes.map { |r| [r[:controller], r[:action], r[:path]] })
        .to eq([["pings", "create", "/pings"], [nil, nil, "/{controller}/{action}/x"]])
    end
  end

  # `to: Controller.action(:name)` and `mount Controller.action(:name)` carry
  # no :controller or :action requirement, so the route was dropped: no row,
  # [strict] passed over an uncovered POST, and a contract declared for the
  # action was listed as stale although the route enforces it.
  describe "a route to a controller action lambda" do
    before do
      stub_const("EpHooksController", Class.new(ActionController::Base) do
        def receive = head(:ok)
      end)
      stub_const("EpGuardedController", Class.new(ActionController::Base) do
        include Permittable

        permit_params(:receive, enforce: true) { required :name, :string }
        def receive = head(:ok)
      end)
      stub_const("EpWrappedController", Class.new(ActionController::Base) do
        use Rack::Runtime
        def receive = head(:ok)
      end)
    end

    let(:controllers) { [EpHooksController, EpGuardedController, EpWrappedController] }

    def descriptors(&draw)
      route_set = ActionDispatch::Routing::RouteSet.new
      route_set.draw(&draw)
      Permittable::OpenAPI.rails_routes(Struct.new(:routes).new(route_set))
    end

    def audited(routes)
      described_class.entries(controllers: controllers, routes: routes, root: nil)
    end

    it "is audited as the controller action it dispatches to" do
      routes = descriptors { post "hook", to: EpHooksController.action(:receive) }
      expect(routes.map { |r| r.slice(:controller, :action, :verb, :path) })
        .to eq([{ controller: "ep_hooks", action: "receive", verb: "post", path: "/hook" }])
      expect(described_class.summary(audited(routes))).to include(actions: 1, uncovered_with_body: 1)
    end

    it "is audited when mounted, once per verb" do
      routes = descriptors { mount EpHooksController.action(:receive) => "/mhook" }
      expect(audited(routes).map { |e| [e.verb, e.path] })
        .to contain_exactly(%w[get /mhook], %w[post /mhook], %w[put /mhook], %w[patch /mhook], %w[delete /mhook])
    end

    it "is found through the controller's own middleware" do
      routes = descriptors { post "wrapped", to: EpWrappedController.action(:receive) }
      expect(routes.map { |r| [r[:controller], r[:action]] }).to eq([%w[ep_wrapped receive]])
    end

    it "is found through a middleware that keeps its inner app under another name" do
      stub_const("InnerMw", Class.new do
        def initialize(app) = @inner = app
        def call(env) = @inner.call(env)
      end)
      stub_const("EpInnerController", Class.new(ActionController::Base) do
        use InnerMw
        def receive = head(:ok)
      end)
      routes = descriptors { post "h", to: EpInnerController.action(:receive) }
      expect(routes.map { |r| [r[:controller], r[:action]] }).to eq([%w[ep_inner receive]])
    end

    it "skips a Rack app whose `app` method takes an argument or raises, as it always did" do
      weird = Class.new do
        def app(_arg) = raise("boom")
        def call(_env) = [200, {}, []]
      end.new
      expect(descriptors { post "w", to: weird }).to eq([])
    end

    it "reports a contract on its action as covered, not stale" do
      routes = descriptors { post "guarded", to: EpGuardedController.action(:receive) }
      found = audited(routes)
      expect(found.map(&:covered?)).to eq([true])
      expect(described_class.stale(controllers: controllers, routes: routes)).to eq({})
    end

    it "reports the contract on its action as stale only when no route reaches it" do
      expect(described_class.stale(controllers: controllers, routes: [])).to eq("ep_guarded" => ["receive"])
    end

    it "is exported like an explicit route" do
      routes = descriptors { post "guarded", to: EpGuardedController.action(:receive) }
      doc = Permittable::OpenAPI.document(controllers: [EpGuardedController], routes: routes)
      expect(doc["paths"]["/guarded"]).to have_key("post")
    end

    it "leaves a lambda of the app's own, and any other Rack app, out" do
      routes = descriptors do
        post "plain", to: ->(_env) { [200, {}, []] }
        mount ->(_env) { [200, {}, []] } => "/rack", as: :rack
      end
      expect(routes).to eq([])
    end

    it "lists a controller lambda it cannot read back as an unaudited row" do
      anonymous = Class.new(ActionController::Base) { def receive = head(:ok) }
      routes = descriptors { post "anon", to: anonymous.action(:receive) }
      found = audited(routes)
      expect(found.map { |e| [e.controller, e.path, e.unaudited] }).to eq([["(endpoint)", "/anon", :endpoint]])
      expect(described_class.format(found)).to include("endpoint route — not audited")
      expect(described_class.summary(found)).to include(uncovered_with_body: 1)
    end
  end
end
