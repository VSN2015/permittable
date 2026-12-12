require "json"
require "open3"
require "action_dispatch"

RSpec.describe Permittable::OpenAPI do
  def controller_class(path: "users", &declaration)
    Class.new(FakeController) do
      include Permittable

      define_singleton_method(:controller_path) { path }
      class_eval(&declaration) if declaration
    end
  end

  # A real controller class for a contract, which Rails can route to and
  # name from a route's `controller:` key (stub_const it as that class).
  def routed_controller_class(path, &declaration)
    IntegrationHarness.build_controller do
      include Permittable

      define_singleton_method(:controller_path) { path }
      class_eval(&declaration)
    end
  end

  # A real route set drawn from a routes.rb-style block, in the shape
  # rails_routes reads: the overlap bugs lived in what Rails generates.
  def rails_app(&draw)
    route_set = ActionDispatch::Routing::RouteSet.new
    route_set.draw(&draw)
    Struct.new(:routes).new(route_set)
  end

  # Every operationId in the document, the unrouted ones included: the
  # whole document is one namespace to a client generator.
  def operation_ids(doc)
    routed = doc["paths"].values.flat_map(&:values)
    unrouted = doc.fetch("x-permittable-controllers", {}).values.flat_map(&:values)
    (routed + unrouted).filter_map { |operation| operation["operationId"] }
  end

  after { Permittable.filter_parameter_registry.reset! }

  it "exposes the shared error components" do
    components = described_class.components
    expect(components["schemas"]["PermittableInvalidParameters"]["required"]).to eq(%w[success error])
    expect(components["responses"].keys).to eq(%w[PermittableBadRequest PermittableUnprocessableEntity])
  end

  describe ".request_body_for" do
    it "returns nil when no contract covers the action" do
      expect(described_class.request_body_for(controller_class, :create)).to be_nil
    end

    it "is required for rooted contracts and top-level required fields, optional otherwise" do
      rooted = controller_class { permit_params(:create, root: :user) { optional :name, :string } }
      expect(described_class.request_body_for(rooted, :create)["required"]).to be(true)

      required_field = controller_class { permit_params(:create) { required :name, :string } }
      expect(described_class.request_body_for(required_field, :create)["required"]).to be(true)

      all_optional = controller_class { permit_params(:create) { optional :name, :string } }
      body = described_class.request_body_for(all_optional, :create)
      expect(body["required"]).to be(false)
      expect(body["content"]["application/json"]["schema"]["properties"]).to have_key("name")
    end
  end

  describe ".operations_for" do
    it "documents explicit actions with operationId, description, and error responses" do
      klass = controller_class(path: "admin/users") do
        permit_params(:create, root: :user, desc: "Register a user") { required :name, :string }
      end
      operations = described_class.operations_for(klass)
      expect(operations.keys).to eq(["create"])
      operation = operations["create"]
      expect(operation["operationId"]).to eq("admin_users_create")
      expect(operation["description"]).to eq("Register a user")
      expect(operation["responses"].keys).to eq(%w[400 422])
    end

    # The same class of leak #76, #78 and #79 closed for other authored values:
    # the contract keeps a frozen copy, and every export hands out a fresh,
    # editable String, so post-processing a generated document in place
    # (" (deprecated)", a gsub! for localisation) works and leaks nowhere.
    describe "desc:" do
      let(:rule_desc) { +"Register a user" }
      let(:field_descs) do
        { name: +"Display name", address: +"Where they live", tags: +"Labels", meta: +"Free-form" }
      end
      let(:klass) do
        rule_desc = self.rule_desc
        descs = field_descs
        controller_class do
          permit_params(:create, desc: rule_desc) do
            required :name, :string, desc: descs[:name]
            optional(:address, desc: descs[:address]) { required :zip, :string, desc: +"Postcode" }
            array :tags, of: :string, desc: descs[:tags]
            optional :meta, :json, desc: descs[:meta]
          end
        end
      end

      def exported_descriptions
        operation = described_class.operations_for(klass)["create"]
        properties = Permittable::JsonSchema.rule(klass.permit_rule_for(:create))["properties"]
        [operation["description"], *properties.values.map { |schema| schema["description"] },
         properties.dig("address", "properties", "zip", "description")]
      end

      it "exports editable descriptions, on the operation and on every field kind" do
        expect(exported_descriptions.map(&:frozen?)).to all(be(false))
        expect { exported_descriptions.each { |text| text << " (deprecated)" } }.not_to raise_error
        expect { exported_descriptions.each { |text| text.gsub!("e", "E") } }.not_to raise_error
      end

      it "leaves later exports and the stored rule unchanged after an in-place edit" do
        exported_descriptions.each { |text| text << " (deprecated)" }
        expect(exported_descriptions).to eq(["Register a user", "Display name", "Where they live", "Labels",
                                             "Free-form", "Postcode"])
        rule = klass.permit_rule_for(:create)
        stored = [rule[:desc], *rule[:fields].map { |f| f[:desc] }]
        expect(stored).to eq(["Register a user", "Display name", "Where they live", "Labels", "Free-form"])
        expect(stored.map(&:frozen?)).to all(be(true))
      end

      it "leaves the host's own Strings as it passed them" do
        klass
        expect([rule_desc, *field_descs.values].map(&:frozen?)).to all(be(false))
        expect(rule_desc).to eq("Register a user")
      end
    end

    it "omits the 400 response for rootless contracts (only a missing root renders 400)" do
      klass = controller_class { permit_params(:index) { optional :page, :integer } }
      expect(described_class.operations_for(klass)["index"]["responses"].keys).to eq(["422"])
    end

    it "marks monitor-mode rules with x-permittable-mode (per-rule declaration only)" do
      monitored = controller_class { permit_params(:create, mode: :monitor) { required :name, :string } }
      expect(described_class.operations_for(monitored)["create"]["x-permittable-mode"]).to eq("monitor")

      enforced = controller_class { permit_params(:create) { required :name, :string } }
      expect(described_class.operations_for(enforced)["create"]).not_to have_key("x-permittable-mode")
    end

    # The rule's object schema carries the flag too, but a requestBody can be
    # absent (an operation whose only fields are path variables), and the
    # operation is what is always there.
    it "flags a rule's finalize on the operation itself, so the marker outlives its requestBody" do
      klass = controller_class do
        permit_params(:create, root: :user) do
          required :name, :string
          finalize { |p| p }
        end
        permit_params(:update) { required :name, :string }
      end
      operations = described_class.operations_for(klass)
      expect(operations["create"]["x-permittable-finalize"]).to be(true)
      expect(operations["update"]).not_to have_key("x-permittable-finalize")
    end

    it "resolves each action through permit_rule_for, so the last matching rule wins" do
      klass = controller_class do
        permit_params { optional :anything, :string }
        permit_params(:create) { required :name, :string }
      end
      operations = described_class.operations_for(klass)
      expect(operations.keys).to eq(["create", "*"])
      create_schema = operations["create"]["requestBody"]["content"]["application/json"]["schema"]
      expect(create_schema["properties"].keys).to eq(["name"])
      expect(operations["*"]["x-permittable-catch-all"]).to be(true)
      expect(operations["*"]).not_to have_key("operationId")
    end

    it "documents a literal \"*\" action name as an ordinary action, not a catch-all, on a plain host" do
      klass = controller_class { permit_params("*") { required :name, :string } }
      operations = described_class.operations_for(klass)
      expect(operations.keys).to eq(["*"])
      expect(operations["*"]).not_to have_key("x-permittable-catch-all")
      expect(operations["*"]["requestBody"]["content"]["application/json"]["schema"]["properties"].keys).to eq(["name"])
    end

    it "documents a literal \"*\" action name on a Rails controller", :integration do
      klass = IntegrationHarness.build_controller do
        include Permittable

        permit_params("*") { required :name, :string }

        def index; end
      end
      expect(described_class.operations_for(klass).keys).to eq(["*"])
    end

    it "expands a catch-all through action_methods on real controllers, excluding the concern's own methods",
       :integration do
      klass = IntegrationHarness.build_controller do
        include Permittable

        permit_params { optional :page, :integer }

        def index; end
        def show; end
      end
      operations = described_class.operations_for(klass)
      expect(operations.keys).to eq(%w[index show])
      expect(operations).not_to have_key("permitted_params")
      expect(operations).not_to have_key("enforce_params_contract")
    end

    # Rails reads a controller's internal methods off its nearest abstract
    # class. For one built on Metal that is Metal itself, which has none of
    # the modules the controller includes, so `render`, `head`, `locale=`
    # and the readers its callbacks and renderers define all counted as actions.
    it "leaves the framework's own methods out of a catch-all's expansion on a Metal controller, and keeps the app's",
       :integration do
      stats = Module.new do
        def stats = nil
      end
      klass = Class.new(ActionController::Metal) do
        include AbstractController::Rendering
        include ActionController::Rendering
        include ActionController::Renderers::All
        include ActionController::Head
        include AbstractController::Callbacks
        include ActionController::Rescue
        include ActionController::StrongParameters
        include Permittable
        include stats

        permit_params(enforce: true) { required :host, :string }

        def create = head(:created)
      end
      expect(klass.action_methods).to include("render", "head", "locale=", "__callbacks")
      expect(described_class.operations_for(klass).keys).to eq(%w[create stats])
    end

    # A framework controller's own action, such as Rails::HealthController#show,
    # is defined in a Rails gem too, but it is an action of the app's subclass.
    # Rails::WelcomeController is in every Rails this gem supports.
    it "keeps an action inherited from a framework controller, which is defined in a Rails gem", :integration do
      require "logger"
      require "rails"
      require "rails/application_controller"
      require "rails/welcome_controller"
      klass = Class.new(Rails::WelcomeController) do
        include Permittable

        permit_params { optional :q, :string }
      end
      expect(klass.instance_method(:index).owner).to eq(Rails::WelcomeController)
      expect(described_class.operations_for(klass).keys).to eq(%w[index])
    end

    # The same rule must not keep what an app's own parent class gets from
    # the framework modules it includes: a class_attribute reader is owned by
    # that class, but it is defined in ActiveSupport, not in the class's file.
    it "still leaves out the class attributes a parent that includes the framework modules defines", :integration do
      parent = Class.new(ActionController::Metal) do
        include AbstractController::Callbacks
        include ActionController::Renderers::All
        include ActionController::Rescue
        include ActionController::Rendering
      end
      klass = Class.new(parent) do
        include Permittable

        permit_params { optional :q, :string }

        def create = nil
        def own = nil
      end
      expect(klass.action_methods).to include("__callbacks", "_renderers", "rescue_handlers")
      expect(described_class.operations_for(klass).keys).to eq(%w[create own])
    end

    # Ruby reports a method's source_location as a realpath, and Bundler's
    # full_gem_path for a git or path gem is only expanded, so a symlinked
    # install path never matched and the filter did nothing.
    describe ".framework_roots" do
      after { described_class.instance_variable_set(:@framework_roots, nil) }

      it "resolves a symlinked gem path to the real one, the way source_location reports it" do
        Dir.mktmpdir do |dir|
          real = File.join(File.realpath(dir), "real")
          Dir.mkdir(real)
          link = File.join(dir, "link")
          File.symlink(real, link)
          described_class.instance_variable_set(:@framework_roots, nil)
          allow(Gem).to receive(:loaded_specs).and_return("actionpack" => double(full_gem_path: link))
          expect(described_class.framework_roots).to eq([File.join(real, "")])
        end
      end
    end
  end

  describe ".document" do
    # The keys a rootless `unknown: :error` JSON body lists as free properties:
    # the routing keys and form keys the runtime exempts.
    let(:form_keys) { Permittable::UNCHECKED_TOP_LEVEL_KEYS.to_h { |key| [key, {}] } }

    it "places routed operations under paths and everything else under x-permittable-controllers" do
      klass = controller_class do
        permit_params(:create, root: :user) { required :name, :string }
        permit_params(:archive) { required :reason, :string }
      end
      doc = described_class.document(
        controllers: [klass],
        info: { "title" => "Test API", "version" => "9.9.9" },
        routes: [{ controller: "users", action: "create", verb: "POST", path: "/users" }]
      )
      expect(doc["openapi"]).to eq("3.1.0")
      expect(doc["info"]).to eq("title" => "Test API", "version" => "9.9.9")
      expect(doc["paths"]["/users"]["post"]["operationId"]).to eq("users_create")
      expect(doc["x-permittable-controllers"]["users"].keys).to eq(["archive"])
      expect(doc["components"]["schemas"]).to have_key("PermittableInvalidParameters")
    end

    # Rails routes any verb in ActionDispatch::Request::HTTP_METHODS, WebDAV
    # and CalDAV ones included, but a Path Item has fields for eight. A
    # `report` key made the whole document fail validation.
    it "documents only OpenAPI's own verbs under paths, and keeps an operation reached by no other verb visible" do
      klass = controller_class(path: "calendars") do
        permit_params(:query) { optional :q, :string }
        permit_params(:sync) { optional :token, :string }
      end
      doc = described_class.document(
        controllers: [klass],
        routes: [
          { controller: "calendars", action: "query", verb: "REPORT", path: "/calendars" },
          { controller: "calendars", action: "query", verb: "SEARCH", path: "/calendars" },
          { controller: "calendars", action: "query", verb: "POST", path: "/calendars" },
          { controller: "calendars", action: "sync", verb: "MKCALENDAR", path: "/calendars/sync" }
        ]
      )
      expect(doc["paths"].keys).to eq(["/calendars"])
      expect(doc["paths"]["/calendars"].keys).to eq(["post"])
      expect(doc["x-permittable-controllers"]["calendars"].keys).to eq(["sync"])
    end

    it "declares a path parameter for every variable the path templates" do
      klass = controller_class { permit_params(:update, root: :user) { required :name, :string } }
      doc = described_class.document(
        controllers: [klass],
        routes: [{ controller: "users", action: "update", verb: "patch", path: "/accounts/{account_id}/users/{id}" }]
      )
      expect(doc["paths"]["/accounts/{account_id}/users/{id}"]["patch"]["parameters"]).to eq(
        [
          { "name" => "account_id", "in" => "path", "required" => true, "schema" => { "type" => "string" } },
          { "name" => "id", "in" => "path", "required" => true, "schema" => { "type" => "string" } }
        ]
      )
    end

    it "omits parameters entirely for a path that templates nothing" do
      klass = controller_class { permit_params(:create) { required :name, :string } }
      doc = described_class.document(controllers: [klass],
                                     routes: [{ controller: "users", action: "create", verb: "post", path: "/users" }])
      expect(doc["paths"]["/users"]["post"]).not_to have_key("parameters")
    end

    context "with a :file field" do
      def upload_document(controller, &draw)
        route_set = ActionDispatch::Routing::RouteSet.new.tap { |routes| routes.draw(&draw) }
        described_class.document(controllers: [controller],
                                 routes: described_class.rails_routes(Struct.new(:routes).new(route_set)))
      end

      let(:uploads) do
        IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "avatars"
          permit_params :create, root: :avatar, unknown: :error do
            required :name, :string
            required :image, :file
            array :tags, of: :string
            optional :address do
              required :city, :string
              optional :scan, :file
            end
            array :items, length: 0..3, desc: "Line items" do
              optional :photo, :file
              optional :label, :string
              array :marks, of: :string
            end
            optional :meta, nullable: true, desc: "Extras" do
              required :pin, :string
            end
            array :spare, of: :file, nullable: true
          end
          permit_params(:update) do
            required :id, :integer
            array :docs, of: :file
            optional :cover, :file
          end
          permit_params(:destroy) { required :reason, :string }
          def create
            items = permitted_params[:items].map do |i|
              i.to_h.transform_values { |v| v.respond_to?(:original_filename) ? v.original_filename : v }
            end
            render(json: { names: permitted_params[:image].original_filename, items: items })
          end
        end
      end

      let(:paths) do
        upload_document(uploads) { resources :avatars, only: %i[create update destroy] }["paths"]
      end

      def multipart_schema(operation)
        content = operation["requestBody"]["content"]
        expect(content.keys).to eq(["multipart/form-data"])
        content["multipart/form-data"]["schema"]
      end

      it "leaves a required date field out of the flat body's required list, and lists its parts under unknown: :error" do
        klass = controller_class(path: "avatars") do
          permit_params(:create, unknown: :error) do
            required :taken_on, :date
            optional :photo, :file
          end
        end
        doc = described_class.document(
          controllers: [klass], routes: [{ controller: "avatars", action: "create", verb: "POST", path: "/avatars" }]
        )
        schema = doc["paths"]["/avatars"]["post"]["requestBody"]["content"]["multipart/form-data"]["schema"]
        # A date_select upload sends the parts, never the key, so the flat
        # body cannot ask for the key.
        expect(schema).not_to have_key("required")
        expect(schema["properties"].keys).to include("taken_on(1i)", "taken_on(2i)", "taken_on(3i)")
      end

      it "documents the body as multipart/form-data, and only for the operations that carry a file" do
        expect(multipart_schema(paths["/avatars"]["post"])).to be_a(Hash)
        expect(multipart_schema(paths["/avatars/{id}"]["patch"])).to be_a(Hash)
        expect(paths["/avatars/{id}"]["delete"]).not_to have_key("requestBody")
      end

      it "names the parts the way Rails reads them: a rooted rule's brackets, [] for arrays, nesting in brackets" do
        schema = multipart_schema(paths["/avatars"]["post"])
        file = { "type" => "string", "contentMediaType" => "application/octet-stream" }
        expect(schema["properties"]).to eq(
          "avatar[name]" => { "type" => "string", "minLength" => 1 },
          "avatar[image]" => file,
          "avatar[tags][]" => { "type" => "array", "items" => { "type" => "string" } },
          "avatar[address][city]" => { "type" => "string", "minLength" => 1 },
          "avatar[address][scan]" => file,
          "avatar[meta][pin]" => { "type" => "string", "minLength" => 1 },
          "avatar[spare][]" => { "type" => "array", "items" => file },
          # under unknown: :error a nullable container's null part is listed too
          "avatar[meta]" => { "const" => "" },
          "avatar[spare]" => { "const" => "" }
        )
        # a required leaf is required only while every parent on its way is
        expect(schema["required"]).to eq(["avatar[name]", "avatar[image]"])
      end

      it "sends an array of hashes with an index, as fields_for renders it, one pattern per leaf" do
        patterns = multipart_schema(paths["/avatars"]["post"])["patternProperties"]
        file = { "type" => "string", "contentMediaType" => "application/octet-stream" }
        expect(patterns).to eq(
          # unknown: :error refuses unlisted names, so a part outside the root, which the runtime ignores, is let through
          '^(?!avatar(?:\[|$))' => {},
          '^avatar\[items\]\[-?\d+\]\[photo\]$' => file,
          '^avatar\[items\]\[-?\d+\]\[label\]$' => { "type" => "string" },
          '^avatar\[items\]\[-?\d+\]\[marks\]\[\]$' => { "type" => "array", "items" => { "type" => "string" } }
        )
      end

      it "keeps what the flat body cannot say in x-permittable-form-groups, one entry per container" do
        groups = multipart_schema(paths["/avatars"]["post"])["x-permittable-form-groups"]
        expect(groups).to eq(
          "avatar[address]" => { "required" => false },
          "avatar[items]" => { "required" => false, "maxItems" => 3, "minItems" => 0, "description" => "Line items" },
          "avatar[meta]" => { "required" => false, "nullable" => true, "description" => "Extras" },
          "avatar[spare]" => { "required" => false, "nullable" => true }
        )
      end

      context "with containers inside an array element, odd names and nullable containers" do
        let(:forms) do
          IntegrationHarness.build_controller do
            include Permittable

            def self.controller_path = "forms"
            permit_params :create, root: :avatar do
              array :items, required: true do
                required :photo, :file
                required :info do
                  required :code, :string
                end
              end
              array :'line-items' do
                optional :'scan-file', :file
                optional :'my note', :string
              end
              array :docs, of: :file, nullable: true
              array :need, of: :file, required: true, nullable: true
              optional :meta, nullable: true do
                optional :kind, :string
              end
            end
            def create
              render(json: permitted_params.to_h.slice("docs", "need", "meta"))
            end
          end
        end

        let(:schema) do
          operation = upload_document(forms) { resources :forms, only: %i[create] }["paths"]["/forms"]["post"]
          multipart_schema(operation)
        end

        it "marks a hash that an element requires as required, as the runtime does" do
          expect(schema["x-permittable-form-groups"]["avatar[items][][info]"]).to eq("required" => true)
        end

        it "escapes only ECMA-262 syntax characters in a pattern, so Unicode mode compiles it" do
          patterns = schema["patternProperties"].keys.grep(/line/)
          expect(patterns).to eq(['^avatar\[line-items\]\[-?\d+\]\[scan-file\]$', '^avatar\[line-items\]\[-?\d+\]\[my note\]$'])
          unless ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |d| File.executable?(File.join(d, "node")) }
            skip "node is not on PATH"
          end

          script = 'JSON.parse(require("fs").readFileSync(0, "utf8")).forEach(p => new RegExp(p, "u"))'
          _out, err, status = Open3.capture3("node", "-e", script, stdin_data: JSON.generate(schema["patternProperties"].keys))
          expect(status).to be_success, err
        end

        it "documents a nullable container's null under the bracket name a client sends it as" do
          expect(schema["properties"]["avatar[docs][]"]["type"]).to eq("array")
          expect(schema["x-permittable-form-groups"]).to include("avatar[docs]" => { "required" => false, "nullable" => true },
                                                                 "avatar[need]" => { "required" => true, "nullable" => true },
                                                                 "avatar[meta]" => { "required" => false, "nullable" => true })
          # its null has no [] part, so the required list cannot demand one; the group says required
          expect(schema.fetch("required", [])).not_to include("avatar[need][]")
          required = [["avatar[items][0][photo]", "x", "p.txt"], ["avatar[items][0][info][code]", "c"]]
          nulls = %w[docs need meta].map { |name| ["avatar[#{name}]", ""] }
          result = IntegrationHarness.dispatch(forms, :create, method: "POST", multipart: required + nulls)
          expect([result.status, JSON.parse(result.body)]).to eq([200, { "docs" => nil, "need" => nil, "meta" => nil }])
        end
      end

      context "with unknown: :error" do
        let(:strict) do
          IntegrationHarness.build_controller do
            include Permittable

            def self.controller_path = "strict"
            permit_params :create, root: :avatar, unknown: :error do
              required :doc, :file
              array :docs, of: :file, nullable: true
              optional :meta, nullable: true do
                optional :pin, :string
              end
              array :items do
                optional :photo, :file
              end
              optional :extra, :json
            end
            permit_params(:update, unknown: :error) { required :scan, :file }
            def create = permitted_params && head(:ok)
            def update = permitted_params && head(:ok)
          end
        end

        let(:strict_paths) { upload_document(strict) { resources :strict, only: %i[create update] }["paths"] }

        # What a validator applies to a part name: listed, matched, or let through.
        def part_allowed?(schema, name)
          schema["properties"].key?(name) || schema["additionalProperties"] != false ||
            schema.fetch("patternProperties", {}).keys.any? { |pattern| Regexp.new(pattern).match?(name) }
        end

        it "refuses an undeclared part at every level, as the server does, and allows every part it accepts" do
          schema = multipart_schema(strict_paths["/strict"]["post"])
          expect(schema["additionalProperties"]).to be(false)
          accepted = ["avatar[doc]", "avatar[docs][]", "avatar[docs]", "avatar[meta]", "avatar[meta][pin]",
                      "avatar[items][3][photo]", "avatar[extra][any]", "authenticity_token"]
          refused = ["avatar[bogus]", "avatar[meta][bogus]", "avatar[items][0][bogus]"]
          expect(accepted.reject { |name| part_allowed?(schema, name) }).to eq([])
          expect(refused.select { |name| part_allowed?(schema, name) }).to eq([])

          ok = [["avatar[doc]", "x", "d.txt"], ["avatar[docs]", ""], ["avatar[meta]", ""],
                ["avatar[items][3][photo]", "p", "p.txt"], ["avatar[extra][any]", "1"], ["authenticity_token", "t"]]
          expect(IntegrationHarness.dispatch(strict, :create, method: "POST", multipart: ok).status).to eq(200)
          refused.each do |name|
            result = IntegrationHarness.dispatch(strict, :create, method: "POST", multipart: ok - [["avatar[meta]", ""]] + [[name, "v"]])
            expect([name, result.status]).to eq([name, 422])
          end
        end

        it "refuses an undeclared part of a rootless rule and keeps its path variable allowed" do
          schema = multipart_schema(strict_paths["/strict/{id}"]["patch"])
          expect(schema).to include("additionalProperties" => false)
          expect(schema["properties"]).to include("id" => {}, "scan" => anything)
          expect(part_allowed?(schema, "bogus")).to be(false)
        end

        it "lets a rootless rule's body carry the form keys the runtime exempts, as a browser form sends them" do
          schema = multipart_schema(strict_paths["/strict/{id}"]["patch"])
          scan = [["scan", "x", "s.txt"]]
          Permittable::FORM_KEYS.each do |key|
            result = IntegrationHarness.dispatch(strict, :update, method: "PATCH", multipart: scan + [[key, "v"]])
            expect([key, part_allowed?(schema, key), result.status]).to eq([key, true, 200])
          end
          expect(IntegrationHarness.dispatch(strict, :update, method: "PATCH", multipart: scan + [%w[bogus v]]).status).to eq(422)
          expect(part_allowed?(schema, "xauthenticity_token")).to be(false)
        end
      end

      it "names a rootless rule's parts by their bare names, and an array of files docs[]" do
        patch = paths["/avatars/{id}"]["patch"]
        expect(multipart_schema(patch)["properties"].keys).to eq(["docs[]", "cover"])
        expect(multipart_schema(patch)["properties"]["docs[]"])
          .to eq("type" => "array", "items" => { "type" => "string", "contentMediaType" => "application/octet-stream" })
      end

      it "still moves a rootless path-named field out of a multipart body" do
        patch = paths["/avatars/{id}"]["patch"]
        expect(patch["parameters"].first["name"]).to eq("id")
        expect(multipart_schema(patch)["properties"]).not_to have_key("id")
      end

      it "describes a body the server accepts: a request built from the exported part names" do
        schema = multipart_schema(paths["/avatars"]["post"])
        # a nullable container's null part ({"const"=>""}) and the outside-root
        # pattern are alternatives to a full body, not parts of one
        parts = schema["properties"].reject { |_, leaf| leaf.key?("const") }.flat_map do |name, leaf|
          file = (leaf["items"] || leaf).key?("contentMediaType")
          Array.new(leaf["type"] == "array" ? 2 : 1) { |i| [name, file ? "hi" : "text", (file ? "f#{i}.txt" : nil)] }
        end
        # two elements, the second without its optional photo, named from the patterns
        schema["patternProperties"].each_key.grep_v(/\A\^\(\?!/) do |pattern|
          template = pattern[1..-2].delete("\\")
          file = schema["patternProperties"][pattern]["contentMediaType"]
          [0, 1].each do |i|
            next if file && i == 1

            parts << [template.sub("-?d+", i.to_s), "v#{i}", (file ? "p.txt" : nil)]
          end
        end
        result = IntegrationHarness.dispatch(uploads, :create, method: "POST", multipart: parts)
        expect([result.status,
                JSON.parse(result.body)]).to eq([200,
                                                 { "names" => "f0.txt",
                                                   "items" => [{ "photo" => "p.txt", "label" => "v0", "marks" => ["v0"] },
                                                               { "label" => "v1", "marks" => ["v1"] }] }])
      end

      it "documents the negative index the server reads, as strong params does" do
        schema = multipart_schema(paths["/avatars"]["post"])
        name = "avatar[items][-1][label]"
        expect(schema["patternProperties"].keys.grep_v(/\A\^\(\?!/).any? { |pattern| name.match?(pattern) }).to be(true)
        parts = [["avatar[name]", "n"], ["avatar[image]", "x", "p.txt"], [name, "v"]]
        result = IntegrationHarness.dispatch(uploads, :create, method: "POST", multipart: parts)
        expect([result.status, JSON.parse(result.body)["items"]]).to eq([200, [{ "label" => "v" }]])
      end
    end

    context "with containers in a multipart body" do
      def form_controller(&declaration)
        IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "forms"
          class_eval(&declaration)
          def create = render(json: permitted_params.to_h.slice("address", "on"))
        end
      end

      def form_schema_of(controller)
        doc = described_class.document(
          controllers: [controller], routes: [{ controller: "forms", action: "create", verb: "POST", path: "/forms" }]
        )
        doc["paths"]["/forms"]["post"]["requestBody"]["content"]["multipart/form-data"]["schema"]
      end

      it "does not flat-require the parts of a nullable container, as the runtime accepts its null" do
        controller = form_controller do
          permit_params :create, root: :user do
            required :avatar, :file
            required :address, nullable: true do
              required :city, :string
              required :geo do
                required :lat, :string
              end
            end
          end
        end
        schema = form_schema_of(controller)
        expect(schema["required"]).to eq(["user[avatar]"])
        null_address = [["user[avatar]", "x", "a.png"], ["user[address]", ""]]
        expect(TinyJsonSchema.valid?(schema, null_address.to_h { |name, value, _| [name, value] })).to be(true)
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", multipart: null_address).status).to eq(200)
        # a hash that is sent still needs its required parts
        sent = [["user[avatar]", "x", "a.png"], ["user[address][city]", "c"], ["user[address][geo][lat]", "1"]]
        expect(IntegrationHarness.dispatch(controller, :create, method: "POST", multipart: sent).status).to eq(200)
      end

      it "still asks for a required nullable container: its null part, or the parts it requires" do
        controller = form_controller do
          permit_params :create do
            required :doc, :file
            required :a, nullable: true do
              required(:b) { required :c, :string }
              optional :e, :string
              required :n, nullable: true do
                required :m, :string
              end
            end
          end
        end
        schema = form_schema_of(controller)
        doc = ["doc", "x", "d.txt"]
        verdicts = {
          "omitted" => [[doc], 422], "only an optional part" => [[doc, %w[a[e] z]], 422],
          "null" => [[doc, ["a", ""]], 200], "only a nested null" => [[doc, ["a[n]", ""]], 422],
          "its required parts and a nested null" => [[doc, ["a[b][c]", "1"], ["a[n]", ""]], 200]
        }
        verdicts.each do |label, (parts, status)|
          body = parts.to_h { |name, value, _| [name, value] }
          result = IntegrationHarness.dispatch(controller, :create, method: "POST", multipart: parts)
          expect([label, TinyJsonSchema.valid?(schema, body), result.status]).to eq([label, status == 200, status])
        end
      end

      it "carries a date field's clauses over under the flat part names, as the runtime enforces them" do
        controller = form_controller do
          permit_params :create, root: :user, unknown: :error do
            required :doc, :file
            required :on, :date
            required :address do
              required :since, :date
            end
          end
        end
        schema = form_schema_of(controller)
        parts = ->(container, name) { (1..3).to_h { |i| ["#{container}[#{name}(#{i}i)]", i == 1 ? "2020" : "1"] } }
        base = { "user[doc]" => "x" }
        ok = base.merge(parts.call("user", "on"), parts.call("user[address]", "since"))
        keys = base.merge("user[on]" => "2020-01-02", "user[address][since]" => "2020-01-02")
        lone = ok.merge("user[on(4i)]" => "1")
        verdicts = {
          "parts" => [ok, 200], "keys" => [keys, 200],
          "no date" => [base, 422], "no nested date" => [base.merge(parts.call("user", "on")), 422],
          "key and parts" => [ok.merge("user[on]" => "2020-01-02"), 422], "lone part" => [lone, 422]
        }
        verdicts.each do |label, (body, status)|
          multipart = body.map { |name, value| name == "user[doc]" ? [name, value, "d.txt"] : [name, value] }
          result = IntegrationHarness.dispatch(controller, :create, method: "POST", multipart: multipart)
          expect([label, TinyJsonSchema.valid?(schema, body), result.status]).to eq([label, status == 200, status])
        end
      end

      it "leaves a date field's clauses off when its container may be absent or is repeated" do
        controller = form_controller do
          permit_params :create, root: :user do
            required :doc, :file
            optional :address do
              required :since, :date
            end
            array :stays do
              required :on, :date
            end
          end
        end
        schema = form_schema_of(controller)
        expect(schema.keys & %w[anyOf allOf not dependentRequired]).to eq([])
      end
    end

    # Rails merges the router's path parameters over the body's keys, so a
    # rootless field the route fills from the URL is read from the URL and
    # validated there: `PATCH /widgets/7` with a body of {"name":"x"} is a
    # 200 whatever the body says of `id`, and `PATCH /widgets/abc` is a 422.
    context "with a rootless field named like a path variable" do
      def widgets_document(controller, &draw)
        route_set = ActionDispatch::Routing::RouteSet.new.tap { |routes| routes.draw(&draw) }
        described_class.document(controllers: [controller],
                                 routes: described_class.rails_routes(Struct.new(:routes).new(route_set)))
      end

      let(:update_widget) do
        IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params :update do
            required :id, :integer, in: 1..1000
            optional :name, :string
          end
          def update = render(json: permitted_params)
        end
      end

      it "documents the field as the path parameter's schema, not as a body property" do
        patch = widgets_document(update_widget) { resources :widgets, only: :update }["paths"]["/widgets/{id}"]["patch"]

        expect(patch["parameters"]).to eq(
          [{ "name" => "id", "in" => "path", "required" => true,
             "schema" => { "type" => "integer", "minimum" => 1, "maximum" => 1000 } }]
        )
        expect(patch["requestBody"]["required"]).to be(false)
        expect(patch["requestBody"]["content"]["application/json"]["schema"])
          .to eq("type" => "object", "properties" => { "name" => { "type" => "string" } })
      end

      it "describes what a request does: the path value is validated, the body need not carry it" do
        ok = IntegrationHarness.dispatch(update_widget, :update, method: "PATCH", path_params: { id: "7" },
                                                                 json: { name: "x" })
        expect([ok.status, JSON.parse(ok.body)]).to eq([200, { "id" => 7, "name" => "x" }])
        %w[abc 2000].each do |id|
          bad = IntegrationHarness.dispatch(update_widget, :update, method: "PATCH", path_params: { id: id },
                                                                    json: { name: "x" })
          expect(bad.status).to eq(422)
        end
      end

      it "drops the request body when the path parameters were its only fields" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:update, unknown: :error) { required :id, :integer }
        end
        patch = widgets_document(controller) { resources :widgets, only: :update }["paths"]["/widgets/{id}"]["patch"]

        expect(patch["parameters"].first["schema"]).to eq("type" => "integer")
        expect(patch).not_to have_key("requestBody")
      end

      # A path parameter is exempt from the unknown-key check and the URL
      # overwrites the body's value, so `{"id":7,"name":"x"}` (what a Rails
      # form sends) is a 200 on PATCH /widgets/7 under unknown: :error.
      it "keeps unknown: :error on what is left of the body, with the moved name as a free property" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:update, unknown: :error) do
            required :id, :integer
            required :name, :string
          end
          def update = render(json: permitted_params)
        end
        patch = widgets_document(controller) { resources :widgets, only: :update }["paths"]["/widgets/{id}"]["patch"]

        expect(patch["requestBody"]["required"]).to be(true)
        expect(patch["requestBody"]["content"]["application/json"]["schema"]).to eq(
          "type" => "object",
          "properties" => { "name" => { "type" => "string", "minLength" => 1 } }.merge(form_keys).merge("id" => {}),
          "required" => ["name"], "additionalProperties" => false
        )
        ok = IntegrationHarness.dispatch(controller, :update, method: "PATCH", path_params: { id: "7" },
                                                              json: { id: 7, name: "x" })
        expect([ok.status, JSON.parse(ok.body)]).to eq([200, { "id" => 7, "name" => "x" }])
      end

      # The runtime exempts Rails' form keys at the top of a rootless
      # contract, so a JSON body carrying them (a form's fields sent as JSON, a
      # client echoing a record back) is a 200 under unknown: :error.
      context "with the form keys under unknown: :error" do
        def strict_form_controller(root: nil, &fields)
          IntegrationHarness.build_controller do
            include Permittable

            def self.controller_path = "widgets"
            permit_params(:create, root: root, unknown: :error, &fields)
            def create = render(json: permitted_params)
          end
        end

        def body_schema(controller, media_type = "application/json")
          paths = widgets_document(controller) { resources :widgets, only: :create }["paths"]
          paths["/widgets"]["post"]["requestBody"]["content"][media_type]["schema"]
        end

        def renamed_token_controller(&fields)
          IntegrationHarness.build_controller do
            self.request_forgery_protection_token = :csrf_token

            include Permittable

            def self.controller_path = "widgets"
            permit_params(:create, :update, unknown: :error, &fields)
            def create = render(json: permitted_params)
            def update = render(json: permitted_params)
          end
        end

        let(:keys) { form_keys.keys }
        let(:rootless) { strict_form_controller { required :name, :string } }

        it "lets a rootless rule's JSON body carry them as free optional properties, as the runtime accepts them" do
          schema = body_schema(rootless)
          expect(schema["additionalProperties"]).to be(false)
          expect(schema["required"]).to eq(["name"])
          keys.each do |key|
            expect([key, schema["properties"][key]]).to eq([key, {}])
            body = { "name" => "x", key => "v" }
            expect([key, TinyJsonSchema.valid?(schema, body)]).to eq([key, true])
            expect([key, IntegrationHarness.dispatch(rootless, :create, method: "POST", json: body).status]).to eq([key, 200])
          end
        end

        it "lets a rootless rule's JSON body carry the routing keys and a renamed CSRF token, as the runtime accepts them" do
          renamed = renamed_token_controller { required :name, :string }
          schema = body_schema(renamed)
          (Permittable::ROUTING_KEYS + %w[csrf_token]).each do |key|
            body = { "name" => "x", key => "v" }
            expect([key, schema["properties"][key]]).to eq([key, {}])
            expect([key, TinyJsonSchema.valid?(schema, body)]).to eq([key, true])
            expect([key, IntegrationHarness.dispatch(renamed, :create, method: "POST", json: body).status]).to eq([key, 200])
          end
          expect(schema["properties"].keys).to eq(%w[name] + Permittable::UNCHECKED_TOP_LEVEL_KEYS + %w[csrf_token])
        end

        it "keeps the renamed CSRF token in a body rebuilt for a route with a path parameter or a default" do
          renamed = renamed_token_controller { optional :name, :string }
          paths = widgets_document(renamed) do
            resources :widgets, only: :update
            post "w/special", to: "widgets#create", defaults: { kind: "x" }
          end["paths"]
          [paths["/widgets/{id}"]["patch"], paths["/w/special"]["post"]].each do |operation|
            schema = operation["requestBody"]["content"]["application/json"]["schema"]
            expect(schema["properties"]["csrf_token"]).to eq({})
          end
        end

        it "lets a rootless rule's multipart body carry them too" do
          renamed = renamed_token_controller { required :scan, :file }
          schema = body_schema(renamed, "multipart/form-data")
          scan = [["scan", "x", "s.txt"]]
          (Permittable::ROUTING_KEYS + %w[csrf_token]).each do |key|
            allowed = schema["patternProperties"].keys.any? { |pattern| Regexp.new(pattern).match?(key) }
            result = IntegrationHarness.dispatch(renamed, :create, method: "POST", multipart: scan + [[key, "v"]])
            expect([key, allowed, result.status]).to eq([key, true, 200])
          end
          expect(schema["patternProperties"].keys.any? { |pattern| Regexp.new(pattern).match?("bogus") }).to be(false)
        end

        it "still refuses any other undeclared key, as the server does" do
          schema = body_schema(rootless)
          body = { "name" => "x", "bogus" => "v" }
          expect(TinyJsonSchema.valid?(schema, body)).to be(false)
          expect(IntegrationHarness.dispatch(rootless, :create, method: "POST", json: body).status).to eq(422)
        end

        it "keeps a form key the contract declares as that field" do
          schema = body_schema(strict_form_controller { optional :commit, :integer })
          expect(schema["properties"]["commit"]).to eq("type" => "integer")
          expect(schema["properties"].keys).to eq(["commit"] + (keys - ["commit"]))
        end

        it "leaves a root: rule's body alone, its form keys being outside the root" do
          schema = body_schema(strict_form_controller(root: :widget) { required :name, :string })
          expect(schema["properties"].keys).to eq(["widget"])
          expect(schema["properties"]["widget"]["properties"].keys).to eq(["name"])
          expect(schema).not_to have_key("additionalProperties")
        end

        it "adds nothing without unknown: :error" do
          lenient = IntegrationHarness.build_controller do
            include Permittable

            def self.controller_path = "widgets"
            permit_params(:create) { required :name, :string }
            def create = head(:ok)
          end
          expect(body_schema(lenient)["properties"].keys).to eq(["name"])
        end

        it "does not change the contract's own JSON Schema, which describes no HTTP body" do
          contract = Permittable::Contract.new(unknown: :error) { required :name, :string }
          expect(contract.json_schema["properties"].keys).to eq(["name"])
        end
      end

      it "keeps a template variable the contract does not declare as a free property under unknown: :error" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:update, :create, unknown: :error) { optional :name, :string }
          def update = render(json: permitted_params)
        end
        paths = widgets_document(controller) do
          scope("(:locale)") { resources :widgets, only: %i[create update] }
        end["paths"]

        in_body = ->(path, verb) { paths[path][verb]["requestBody"]["content"]["application/json"]["schema"] }
        expect(in_body.call("/widgets/{id}", "patch")["properties"].keys).to eq(%w[name] + form_keys.keys + %w[id])
        expect(in_body.call("/{locale}/widgets/{id}", "patch")["properties"].keys)
          .to eq(%w[name] + form_keys.keys + %w[locale id])
        expect(in_body.call("/widgets", "post")["properties"].keys).to eq(%w[name] + form_keys.keys)
        expect(in_body.call("/{locale}/widgets", "post")["properties"]).to eq(
          { "name" => { "type" => "string" } }.merge(form_keys).merge("locale" => {})
        )
        expect(in_body.call("/widgets/{id}", "patch")["additionalProperties"]).to be(false)
        # What the runtime does with such a body, a stray key still being flagged.
        send_body = lambda do |json|
          IntegrationHarness.dispatch(controller, :update, method: "PATCH", path_params: { id: "7" }, json: json).status
        end
        expect([send_body.call(id: 7, name: "x"), send_body.call(id: { a: 1 }), send_body.call(other: 1)])
          .to eq([200, 200, 422])
      end

      it "leaves a field that is not a scalar in the body: no URL segment can be an array or a hash" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "defs"
          permit_params(:create) { array :id, of: :integer }
          permit_params(:update) { required(:id) { required :a, :integer } }
          permit_params(:show) { optional :id, :json }
          def create = render(json: permitted_params)
        end
        paths = widgets_document(controller) do
          post "defs/:id", to: "defs#create"
          patch "defs/:id", to: "defs#update"
          get "defs/:id", to: "defs#show"
        end["paths"]["/defs/{id}"]

        %w[post patch].each { |verb| expect(paths[verb]["parameters"].first["schema"]).to eq("type" => "string") }
        expect(paths["get"]["parameters"].first["schema"]).to eq("type" => "string")
        body = ->(verb) { paths[verb]["requestBody"]["content"]["application/json"]["schema"] }
        expect(body.call("post")["properties"]["id"]).to eq("type" => "array", "items" => { "type" => "integer" })
        expect(body.call("patch")["properties"]["id"]["type"]).to eq("object")
        expect(paths["get"]["requestBody"]["content"]["application/json"]["schema"]["properties"]["id"])
          .to eq("type" => "object")
        # The URL value is what the contract reads, and a segment is no array.
        bad = IntegrationHarness.dispatch(controller, :create, method: "POST", path_params: { id: "1,2" }, json: {})
        expect(bad.status).to eq(422)
      end

      it "documents the path parameter without a default or a null type: the URL always supplies a value" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:show) { optional :id, :integer, default: 5 }
          permit_params(:update) { optional :id, :integer, nullable: true }
          permit_params(:destroy) { optional :id, :string, in: %w[a b], nullable: true, desc: "Which one" }
        end
        paths = widgets_document(controller) { resources :widgets, only: %i[show update destroy] }["paths"]
        schema = ->(verb) { paths["/widgets/{id}"][verb]["parameters"].first["schema"] }

        expect(schema.call("get")).to eq("type" => "integer")
        expect(schema.call("patch")).to eq("type" => "integer")
        expect(schema.call("delete")).to eq("type" => "string", "enum" => %w[a b], "description" => "Which one")
      end

      it "keeps a rooted contract's field in the body: there it is a body field" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:update, root: :widget) { required :id, :integer }
        end
        patch = widgets_document(controller) { resources :widgets, only: :update }["paths"]["/widgets/{id}"]["patch"]

        expect(patch["parameters"].first["schema"]).to eq("type" => "string")
        expect(patch["requestBody"]["content"]["application/json"]["schema"]["properties"]["widget"]["properties"])
          .to have_key("id")
      end

      it "moves the field only on the paths that template it" do
        controller = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:update, :create) do
            required :locale, :string, in: %w[en fr]
            optional :name, :string
          end
        end
        paths = widgets_document(controller) do
          scope("(:locale)") { resources :widgets, only: %i[create update] }
        end["paths"]

        in_body = ->(path, verb) { paths[path][verb]["requestBody"]["content"]["application/json"]["schema"] }
        expect(in_body.call("/widgets", "post")["properties"].keys).to eq(%w[locale name])
        expect(in_body.call("/{locale}/widgets", "post")["properties"].keys).to eq(%w[name])
        expect(paths["/{locale}/widgets"]["post"]["parameters"].first["schema"])
          .to eq("type" => "string", "minLength" => 1, "enum" => %w[en fr])
        expect(paths["/widgets/{id}"]["patch"]["parameters"].map { |p| p["name"] }).to eq(["id"])
        expect(in_body.call("/widgets/{id}", "patch")["properties"].keys).to eq(%w[locale name])
      end

      it "follows the route's own spelling when its path is shared with another's" do
        pages = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "pages"
          permit_params(:create) do
            required :slug, :string
            optional :title, :string
          end
        end
        route_set = ActionDispatch::Routing::RouteSet.new.tap do |routes|
          routes.draw do
            scope("(:locale)") do
              root to: "home#index"
              post ":slug", to: "pages#create"
            end
          end
        end
        doc = described_class.document(
          controllers: [pages], routes: described_class.rails_routes(Struct.new(:routes).new(route_set))
        )

        create = doc["paths"]["/{locale}"]["post"]
        expect(create["x-permittable-path"]).to eq("/{slug}")
        expect(create["parameters"].first).to include("name" => "locale", "schema" => { "type" => "string", "minLength" => 1 })
        expect(create["requestBody"]["content"]["application/json"]["schema"]["properties"].keys).to eq(%w[title])
      end
    end

    # A route's `defaults:` are path parameters too: Rails fills them into
    # path_parameters, which overwrite the body's keys, so `POST /w/special`
    # with {"kind":"zzz"} is a 200 with kind "x". The client controls none
    # of them, and no URL carries them, so they are no path parameter either.
    context "with a rootless field the route fills from defaults:" do
      def widgets_document(controller, &draw)
        route_set = ActionDispatch::Routing::RouteSet.new.tap { |routes| routes.draw(&draw) }
        described_class.document(controllers: [controller],
                                 routes: described_class.rails_routes(Struct.new(:routes).new(route_set)))
      end

      def body_schema(operation) = operation.dig("requestBody", "content", "application/json", "schema")

      let(:controller) do
        IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:create) do
            required :kind, :string, in: %w[x y]
            optional :name, :string
          end
          permit_params(:update, unknown: :error) do
            required :id, :integer, in: 1..99
            optional :name, :string
          end
          permit_params(:destroy, unknown: :error) { optional :name, :string }
          def create = render(json: permitted_params)
          def update = render(json: permitted_params)
        end
      end

      it "leaves the field out of the body and its required list, and declares no path parameter" do
        post = widgets_document(controller) do
          post "w/special", to: "widgets#create", defaults: { kind: "x" }
        end["paths"]["/w/special"]["post"]

        expect(post).not_to have_key("parameters")
        expect(body_schema(post)).to eq("type" => "object", "properties" => { "name" => { "type" => "string" } })
        # What the runtime does with it: the default wins over any body.
        %w[x y zzz].each do |kind|
          reply = IntegrationHarness.dispatch(controller, :create, method: "POST", path_params: { kind: "x" },
                                                                   json: { kind: kind })
          expect([reply.status, JSON.parse(reply.body)]).to eq([200, { "kind" => "x" }])
        end
      end

      it "keeps the name as a free, never-required property under unknown: :error, declared or not" do
        paths = widgets_document(controller) do
          patch "w/special", to: "widgets#update", defaults: { id: "5" }
          delete "w/special", to: "widgets#destroy", defaults: { kind: "x" }
        end["paths"]["/w/special"]

        expect(body_schema(paths["patch"])).to eq(
          "type" => "object",
          "properties" => { "name" => { "type" => "string" } }.merge(form_keys).merge("id" => {}),
          "additionalProperties" => false
        )
        # DELETE carries no body: the declared field is a query parameter, and
        # an unlisted query name is never refused by the document.
        expect(paths["delete"]).not_to have_key("requestBody")
        expect(paths["delete"]["parameters"].map { |p| p.values_at("name", "in") }).to eq([%w[name query]])
        ok = IntegrationHarness.dispatch(controller, :update, method: "PATCH", path_params: { id: "5" },
                                                              json: { id: 500 })
        expect(ok.status).to eq(200)
      end

      it "treats an optional segment's default as the path parameter only where the URL carries it" do
        paths = widgets_document(controller) do
          patch "o(/:id)", to: "widgets#update", defaults: { id: "5" }
        end["paths"]

        bare = paths["/o"]["patch"]
        expect(bare).not_to have_key("parameters")
        expect(body_schema(bare)["properties"])
          .to eq({ "name" => { "type" => "string" } }.merge(form_keys).merge("id" => {}))
        expect(body_schema(bare)).not_to have_key("required")
        expect(paths["/o/{id}"]["patch"]["parameters"].map { |p| p["name"] }).to eq(%w[id])
        expect(paths["/o/{id}"]["patch"]["parameters"].first["schema"]).to include("type" => "integer")
      end

      it "drops a body the defaults left empty" do
        post = widgets_document(controller) do
          post "w/special", to: "widgets#create", defaults: { kind: "x", format: "json" }
        end["paths"]["/w/special"]["post"]
        expect(body_schema(post)["properties"].keys).to eq(%w[name])

        only_kind = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:create) { required :kind, :string }
        end
        post = widgets_document(only_kind) do
          post "w/special", to: "widgets#create", defaults: { kind: "x" }
        end["paths"]["/w/special"]["post"]
        expect(post).not_to have_key("requestBody")
      end

      it "leaves a rooted contract's body alone, its field being inside the root" do
        rooted = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:create, root: :widget) { required :kind, :string }
        end
        post = widgets_document(rooted) do
          post "w/special", to: "widgets#create", defaults: { kind: "x" }
        end["paths"]["/w/special"]["post"]
        expect(body_schema(post)["required"]).to eq(%w[widget])
      end

      it "keeps a name in the body when any route sharing the slot leaves it to the client" do
        paths = widgets_document(controller) do
          post "dup", to: "widgets#create", defaults: { kind: "l" }, constraints: ->(r) { r.headers["X-L"] }
          post "dup", to: "widgets#create"
        end["paths"]

        body = body_schema(paths["/dup"]["post"])
        expect(body["properties"].keys).to eq(%w[kind name])
        expect(body["required"]).to eq(%w[kind])
      end

      it "treats a route's format: default like any other default: the field leaves the body and its required list" do
        formatted = IntegrationHarness.build_controller do
          include Permittable

          def self.controller_path = "widgets"
          permit_params(:create, unknown: :error) do
            required :format, :string
            optional :name, :string
          end
          def create = render(json: permitted_params)
        end
        post = widgets_document(formatted) do
          post "w/special", to: "widgets#create", defaults: { format: "json" }
          post "dup", to: "widgets#create", defaults: { format: "json" }, constraints: ->(r) { r.headers["X-L"] }
          post "dup", to: "widgets#create"
        end["paths"]
        schema = body_schema(post["/w/special"]["post"])
        expect(schema["properties"]["format"]).to eq({})
        expect(schema).not_to have_key("required")
        # What the runtime does: the default fills `format`, so a body without it is accepted.
        reply = IntegrationHarness.dispatch(formatted, :create, method: "POST", path_params: { format: "json" },
                                                                json: { name: "x" })
        expect([reply.status, JSON.parse(reply.body)]).to eq([200, { "format" => "json", "name" => "x" }])
        # A route sharing the slot that leaves it to the client keeps it required.
        expect(body_schema(post["/dup"]["post"])["required"]).to eq(%w[format])
      end

      it "names the defaults on the descriptor, leaving controller and action out" do
        route_set = ActionDispatch::Routing::RouteSet.new.tap do |routes|
          routes.draw do
            post "w/special", to: "widgets#create", defaults: { kind: "x", format: "json" }
            post "plain", to: "widgets#create"
          end
        end
        routes = described_class.rails_routes(Struct.new(:routes).new(route_set))
        expect(routes.map { |r| [r[:path], r[:defaults]] }).to eq([["/w/special", %w[kind format]], ["/plain", nil]])
      end
    end

    it "keeps a colliding operation visible instead of overwriting it" do
      users = controller_class(path: "users") { permit_params(:create) { required :name, :string } }
      clones = controller_class(path: "clones") { permit_params(:create) { required :other, :string } }
      doc = described_class.document(
        controllers: [users, clones],
        routes: [{ controller: "users", action: "create", verb: "post", path: "/users" },
                 { controller: "clones", action: "create", verb: "post", path: "/users" }]
      )
      expect(doc["paths"]["/users"]["post"]["operationId"]).to eq("users_create")
      expect(doc["x-permittable-controllers"]["clones"]).to have_key("create")
    end

    # Rails dispatches GET /hooks to the explicit route drawn ahead of the
    # `via: :all` one. Declaring `receive` first used to hand it that slot,
    # documenting a GET the server never routes to it and pushing `index`
    # out of `paths`.
    it "documents a verb on a shared path under the route Rails dispatches it to" do
      klass = controller_class(path: "webhooks") do
        permit_params(:receive) { optional :event, :string }
        permit_params(:index) { optional :page, :integer }
      end
      app = rails_app do
        get "hooks", to: "webhooks#index"
        match "hooks", to: "webhooks#receive", via: :all
      end
      doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))

      expect(doc["paths"]["/hooks"].transform_values { |operation| operation["operationId"] }).to eq(
        "get" => "webhooks_index", "post" => "webhooks_receive", "patch" => "webhooks_receive_patch",
        "put" => "webhooks_receive_put", "delete" => "webhooks_receive_delete"
      )
      expect(doc).not_to have_key("x-permittable-controllers")
    end

    # The other way round, the `via: :all` route answers GET too, and the
    # explicit route behind it is never reached: its operation is unrouted.
    it "leaves an operation unrouted when an earlier via: :all route shadows its only route" do
      klass = controller_class(path: "webhooks") do
        permit_params(:index) { optional :page, :integer }
        permit_params(:receive) { optional :event, :string }
      end
      app = rails_app do
        match "hooks", to: "webhooks#receive", via: :all
        get "hooks", to: "webhooks#index"
      end
      doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))

      expect(doc["paths"]["/hooks"].keys).to contain_exactly("get", "post", "put", "patch", "delete")
      expect(doc["paths"]["/hooks"]["get"]["operationId"]).to eq("webhooks_receive")
      expect(doc["x-permittable-controllers"]["webhooks"].keys).to eq(["index"])
    end

    # Rails routes by the route's controller key (`admin/posts`), which names
    # the class; a class may report another controller_path ("posts").
    it "places a controller that overrides controller_path under the route that dispatches to it" do
      klass = IntegrationHarness.build_controller do
        include Permittable

        def self.controller_path = "posts"
        permit_params(:index) { optional :page, :integer }
      end
      stub_const("Admin::PostsController", klass)
      app = rails_app { namespace(:admin) { resources :posts, only: :index } }
      doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))

      expect(doc["paths"]["/admin/posts"]["get"]["parameters"].map { |p| p["name"] }).to eq(["page"])
      expect(doc).not_to have_key("x-permittable-controllers")
    end

    context "with controllers whose controller_path is another class's route key" do
      def pathed(path, field)
        IntegrationHarness.build_controller do
          include Permittable

          define_singleton_method(:controller_path) { path }
          permit_params(:index) { optional field, :integer }
        end
      end

      def exported(controllers, &draw)
        described_class.document(controllers: controllers, routes: described_class.rails_routes(rails_app(&draw)))
      end

      def params_at(doc, path) = doc["paths"][path]["get"]["parameters"].map { |p| p["name"] }

      it "does not claim the route of an unlisted class that its own controller_path names" do
        admin = pathed("posts", :from_admin)
        stub_const("Admin::PostsController", admin)
        stub_const("PostsController", pathed("posts", :from_plain))
        doc = exported([admin]) do
          namespace(:admin) { resources :posts, only: :index }
          resources :posts, only: :index
        end

        expect(doc["paths"].keys).to eq(["/admin/posts"])
        expect(params_at(doc, "/admin/posts")).to eq(["from_admin"])
      end

      it "does not document a route Rails dispatches to an unlisted class with a listed class's contract" do
        admin = pathed("posts", :from_admin)
        stub_const("Admin::PostsController", admin)
        stub_const("PostsController", IntegrationHarness.build_controller { def index; end })
        doc = exported([admin]) { resources :posts, only: :index }

        expect(doc["paths"]).to eq({})
        expect(doc["x-permittable-controllers"]["posts"].keys).to eq(["index"])
      end

      it "does not claim the route of an unlisted class named like its controller_path, whatever the route key" do
        zap = pathed("foo", :from_zap)
        stub_const("ZapController", zap)
        stub_const("FooController", pathed("x", :from_foo))
        doc = exported([zap]) do
          get "foo", to: "foo#index"
          get "zap", to: "zap#index"
        end

        expect(doc["paths"].keys).to eq(["/zap"])
      end

      it "gives each of two listed classes sharing a controller_path its own route" do
        admin = pathed("posts", :from_admin)
        plain = pathed("posts", :from_plain)
        stub_const("Admin::PostsController", admin)
        stub_const("PostsController", plain)
        [[admin, plain], [plain, admin]].each do |listed|
          doc = exported(listed) do
            namespace(:admin) { resources :posts, only: :index }
            resources :posts, only: :index
          end
          expect([params_at(doc, "/admin/posts"), params_at(doc, "/posts")]).to eq([["from_admin"], ["from_plain"]])
        end
      end

      it "reports a shadowed route under the key the route was written with" do
        admin = pathed("posts", :from_admin)
        stub_const("Admin::PostsController", admin)
        home = pathed("home", :from_home)
        stub_const("HomeController", home)
        doc = exported([admin, home]) do
          scope("(:locale)") do
            root to: "home#index"
            get ":slug", to: "admin/posts#index"
          end
        end
        shadows = doc["paths"].values.flat_map(&:values).filter_map { |operation| operation["x-permittable-shadows"] }
        expect(shadows.flatten.map { |entry| entry["controller"] }).to eq(["admin/posts"])
      end
    end

    # OpenAPI requires operationId to be unique across the document, and
    # generated clients name their methods after it. `resources` routes
    # update as PATCH and PUT, and `admin/users` and `admin_users` fold to
    # one id, so the export carried duplicates. Only a colliding id may be
    # renamed: every id is a method name in someone's generated client.
    describe "operationIds" do
      def index_controller(path, *actions)
        controller_class(path: path) { permit_params(*actions) { optional :page, :integer } }
      end

      def route(controller, action, verb, path)
        { controller: controller, action: action, verb: verb, path: path }
      end

      # { [path, verb] => id } for routed operations and
      # { [controller, action] => id } for unrouted ones: where every id sits.
      def ids_by_place(doc)
        routed = doc["paths"].flat_map { |path, operations| operations.map { |verb, op| [[path, verb], op["operationId"]] } }
        unrouted = doc.fetch("x-permittable-controllers", {}).flat_map do |key, operations|
          operations.map { |action, op| [[key, action], op["operationId"]] }
        end
        (routed + unrouted).to_h
      end

      # Every id is a method name in a generated client. Reordering routes.rb,
      # or a controller loading earlier, changes nothing Rails serves, so it
      # must not rename a method either: which collider keeps the plain id,
      # and which suffix each other one takes, is read off the operation,
      # path and verb, never off the order they were found in.
      it "names every collider the same whatever order routes and controllers arrive in" do
        controllers = [
          index_controller("admin/users", :index),
          index_controller("admin_users", :index),
          index_controller("admin", "users_index"),
          controller_class(path: "legacy") { permit_params(:create) { required :name, :string } },
          controller_class(path: "posts") { permit_params(:update) { required :title, :string } },
          controller_class(path: "webhooks") { permit_params(:receive) { optional :event, :string } }
        ]
        routes = [
          route("admin_users", "index", "get", "/admin_users"),
          route("admin/users", "index", "get", "/admin/users"),
          route("legacy", "create", "post", "/admin/legacy"),
          route("legacy", "create", "post", "/legacy"),
          route("posts", "update", "put", "/orgs/{org_id}/posts/{id}"),
          route("posts", "update", "patch", "/orgs/{org_id}/posts/{id}"),
          route("posts", "update", "put", "/posts/{id}"),
          route("posts", "update", "patch", "/posts/{id}"),
          route("webhooks", "receive", "post", "/hooks"),
          route("webhooks", "receive", "get", "/hooks")
        ]
        expected = {
          # Between operations: controller path, then action, as strings.
          ["/admin/users", "get"] => "admin_users_index",
          ["/admin_users", "get"] => "admin_users_index_2",
          %w[admin users_index] => "admin_users_index_3",
          # Within one: the shallowest path, then GET, POST, PATCH, PUT, DELETE.
          ["/legacy", "post"] => "legacy_create",
          ["/admin/legacy", "post"] => "legacy_create_2",
          ["/posts/{id}", "patch"] => "posts_update",
          ["/posts/{id}", "put"] => "posts_update_put",
          ["/orgs/{org_id}/posts/{id}", "patch"] => "posts_update_2",
          ["/orgs/{org_id}/posts/{id}", "put"] => "posts_update_3",
          ["/hooks", "get"] => "webhooks_receive",
          ["/hooks", "post"] => "webhooks_receive_post"
        }
        random = Random.new(68)
        orders = [[controllers, routes], [controllers.reverse, routes.reverse]] +
                 Array.new(8) { [controllers.shuffle(random: random), routes.shuffle(random: random)] }

        orders.each do |listed_controllers, listed_routes|
          doc = described_class.document(controllers: listed_controllers, routes: listed_routes)
          expect(ids_by_place(doc)).to eq(expected)
        end
      end

      # The same guarantee through a real route set: two routes.rb files that
      # draw the same routes in a different order, one of them listing a
      # route's verbs the other way round.
      it "keeps every id when routes.rb draws the same routes in another order" do
        controllers = [
          controller_class(path: "legacy") { permit_params(:create) { required :name, :string } },
          controller_class(path: "users") { permit_params(:update) { required :name, :string } },
          controller_class(path: "webhooks") { permit_params(:receive) { optional :event, :string } }
        ]
        one = rails_app do
          post "admin/legacy", to: "legacy#create"
          post "legacy", to: "legacy#create"
          match "hooks", to: "webhooks#receive", via: %i[post get]
          resources(:orgs, only: []) { resources :users, only: :update }
          resources :users, only: :update
        end
        other = rails_app do
          resources :users, only: :update
          resources(:orgs, only: []) { resources :users, only: :update }
          match "hooks", to: "webhooks#receive", via: %i[get post]
          post "legacy", to: "legacy#create"
          post "admin/legacy", to: "legacy#create"
        end
        ids = [one, other].map do |app|
          ids_by_place(described_class.document(controllers: controllers, routes: described_class.rails_routes(app)))
        end

        expect(ids.last).to eq(ids.first)
        expect(ids.first).to include(["/legacy", "post"] => "legacy_create", ["/hooks", "get"] => "webhooks_receive",
                                     ["/users/{id}", "patch"] => "users_update")
      end

      it "gives the second verb of a shared route its own operationId" do
        klass = controller_class { permit_params(:update, root: :user) { required :name, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: [route("users", "update", "patch", "/users/{id}"), route("users", "update", "put", "/users/{id}")]
        )
        expect(doc["paths"]["/users/{id}"]["patch"]["operationId"]).to eq("users_update")
        expect(doc["paths"]["/users/{id}"]["put"]["operationId"]).to eq("users_update_put")
      end

      # `match via: [:put, :patch]` lists PUT first. Without the preference,
      # that route and the PATCH|PUT pair `resources` generates would give
      # the PATCH method different names.
      it "keeps the plain id on PATCH whichever order the PATCH|PUT pair arrives in" do
        klass = controller_class { permit_params(:update) { required :name, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: [route("users", "update", "put", "/users/{id}"), route("users", "update", "patch", "/users/{id}")]
        )
        expect(doc["paths"]["/users/{id}"]["patch"]["operationId"]).to eq("users_update")
        expect(doc["paths"]["/users/{id}"]["put"]["operationId"]).to eq("users_update_put")
      end

      it "numbers a same-verb collision between two controller paths that fold to one id" do
        doc = described_class.document(
          controllers: [index_controller("admin/users", :index), index_controller("admin_users", :index)],
          routes: [route("admin/users", "index", "get", "/admin/users"), route("admin_users", "index", "get", "/admin_users")]
        )
        expect(doc["paths"]["/admin/users"]["get"]["operationId"]).to eq("admin_users_index")
        expect(doc["paths"]["/admin_users"]["get"]["operationId"]).to eq("admin_users_index_2")
      end

      # A route declared twice is one slot, not a collision with itself.
      it "leaves a unique id alone when its route is declared twice" do
        doc = described_class.document(
          controllers: [index_controller("users", :index)],
          routes: [route("users", "index", "get", "/users"), route("users", "index", "GET", "/users")]
        )
        expect(doc["paths"].keys).to eq(["/users"])
        expect(doc["paths"]["/users"].keys).to eq(["get"])
        expect(doc["paths"]["/users"]["get"]["operationId"]).to eq("users_index")
      end

      # A suffix must not take a name that is some other operation's own id:
      # that operation would then be renamed for a collision it never had.
      it "never takes a naturally unique id for a suffix" do
        doc = described_class.document(
          controllers: [index_controller("admin/users", :index), index_controller("admin_users", :index, :index_get)],
          routes: [route("admin/users", "index", "get", "/admin/users"),
                   route("admin_users", "index", "get", "/admin_users"),
                   route("admin_users", "index_get", "get", "/admin_users/all")]
        )
        expect(doc["paths"]["/admin/users"]["get"]["operationId"]).to eq("admin_users_index")
        expect(doc["paths"]["/admin_users"]["get"]["operationId"]).to eq("admin_users_index_2")
        expect(doc["paths"]["/admin_users/all"]["get"]["operationId"]).to eq("admin_users_index_get")
      end

      it "numbers a slot whose verb suffix is some other operation's own id" do
        doc = described_class.document(
          controllers: [index_controller("admin/users", :index), index_controller("admin_users", :index, :index_post)],
          routes: [route("admin/users", "index", "get", "/admin/users"),
                   route("admin_users", "index", "post", "/admin_users"),
                   route("admin_users", "index_post", "post", "/admin_users/bulk")]
        )
        expect(doc["paths"]["/admin/users"]["get"]["operationId"]).to eq("admin_users_index")
        expect(doc["paths"]["/admin_users"]["post"]["operationId"]).to eq("admin_users_index_2")
        expect(doc["paths"]["/admin_users/bulk"]["post"]["operationId"]).to eq("admin_users_index_post")
      end

      # The suffix names how a slot differs from the one holding the plain
      # id. A second POST beside a POST differs by path, not verb, so
      # `posts_create_post` would say nothing true.
      it "suffixes the verb only where it differs from the plain id's verb" do
        klass = controller_class(path: "posts") { permit_params(:create) { required :title, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: [route("posts", "create", "post", "/posts"), route("posts", "create", "get", "/posts/new"),
                   route("posts", "create", "post", "/{locale}/posts")]
        )
        expect(doc["paths"]["/posts"]["post"]["operationId"]).to eq("posts_create")
        expect(doc["paths"]["/posts/new"]["get"]["operationId"]).to eq("posts_create_get")
        expect(doc["paths"]["/{locale}/posts"]["post"]["operationId"]).to eq("posts_create_2")
      end

      # A PATCH|PUT pair at more than one path (a member route plus its
      # nested copy): PATCH keeps the plain id at every size of group, not
      # only when the group is exactly one pair.
      it "keeps the plain id on PATCH when the PATCH|PUT pair sits at two paths, PUT first" do
        klass = controller_class { permit_params(:update) { required :name, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: [route("users", "update", "put", "/users/{id}"),
                   route("users", "update", "patch", "/users/{id}"),
                   route("users", "update", "put", "/orgs/{org_id}/users/{id}"),
                   route("users", "update", "patch", "/orgs/{org_id}/users/{id}")]
        )
        expect(doc["paths"]["/users/{id}"]["patch"]["operationId"]).to eq("users_update")
        expect(doc["paths"]["/orgs/{org_id}/users/{id}"]["patch"]["operationId"]).to eq("users_update_2")
        expect(doc["paths"]["/users/{id}"]["put"]["operationId"]).to eq("users_update_put")
        expect(doc["paths"]["/orgs/{org_id}/users/{id}"]["put"]["operationId"]).to eq("users_update_3")
      end

      # PATCH-over-PUT is about one operation's two verbs. Between two
      # operations, their controller paths decide, whichever verbs they carry.
      it "does not let a PATCH in one operation take the plain id from a PUT in another" do
        doc = described_class.document(
          controllers: [controller_class(path: "admin/users") { permit_params(:update) { required :name, :string } },
                        controller_class(path: "admin_users") { permit_params(:update) { required :name, :string } }],
          routes: [route("admin/users", "update", "put", "/admin/users/{id}"),
                   route("admin_users", "update", "patch", "/admin_users/{id}")]
        )
        expect(doc["paths"]["/admin/users/{id}"]["put"]["operationId"]).to eq("admin_users_update")
        expect(doc["paths"]["/admin_users/{id}"]["patch"]["operationId"]).to eq("admin_users_update_patch")
      end

      # Passed twice, a controller's routes are all taken by its first pass,
      # so the second landed under x-permittable-controllers as a phantom
      # collision (users_index_2).
      it "documents a controller passed twice once" do
        klass = index_controller("users", :index)
        doc = described_class.document(controllers: [klass, klass], routes: [route("users", "index", "get", "/users")])
        expect(doc).not_to have_key("x-permittable-controllers")
        expect(operation_ids(doc)).to eq(["users_index"])
      end

      # The shapes a real app produces, through the real route set rather than
      # hand-built descriptors: `resources` routes update as PATCH and PUT, and
      # nesting it repeats the pair at a second path.
      it "assigns sensible, unique ids to the routes resources and nested resources generate" do
        route_set = ActionDispatch::Routing::RouteSet.new
        route_set.draw do
          resources :users, only: %i[create update]
          resources(:orgs, only: []) { resources :users, only: %i[update] }
        end
        klass = controller_class do
          permit_params(:create, :update) { required :name, :string }
        end
        doc = described_class.document(controllers: [klass],
                                       routes: described_class.rails_routes(Struct.new(:routes).new(route_set)))

        ids = doc["paths"].to_h { |path, operations| [path, operations.transform_values { |op| op["operationId"] }] }
        expect(ids).to eq(
          "/users" => { "post" => "users_create" },
          "/users/{id}" => { "patch" => "users_update", "put" => "users_update_put" },
          "/orgs/{org_id}/users/{id}" => { "patch" => "users_update_2", "put" => "users_update_3" }
        )
      end

      # An optional segment (`(/:locale)/posts`) documents one operation at
      # two paths under one verb.
      it "numbers one operation placed at two paths under one verb" do
        klass = controller_class(path: "posts") { permit_params(:create) { required :title, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: [route("posts", "create", "post", "/posts"), route("posts", "create", "post", "/{locale}/posts")]
        )
        expect(doc["paths"]["/posts"]["post"]["operationId"]).to eq("posts_create")
        expect(doc["paths"]["/{locale}/posts"]["post"]["operationId"]).to eq("posts_create_2")
      end

      # `via: :all` documents one operation under every verb.
      it "suffixes each verb of an operation routed under all of them" do
        klass = controller_class(path: "webhooks") { permit_params(:receive) { optional :event, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: %w[get post put patch delete].map { |verb| route("webhooks", "receive", verb, "/webhooks") }
        )
        expect(doc["paths"]["/webhooks"].transform_values { |operation| operation["operationId"] }).to eq(
          "get" => "webhooks_receive", "post" => "webhooks_receive_post", "put" => "webhooks_receive_put",
          "patch" => "webhooks_receive_patch", "delete" => "webhooks_receive_delete"
        )
      end

      # x-permittable-controllers is in the same document and feeds the same
      # client generators. The routed operation keeps the plain id even when
      # the unrouted one comes first: `paths` is what a client calls.
      it "keeps unrouted operations unique against routed ones, without renaming the routed one" do
        doc = described_class.document(
          controllers: [index_controller("admin_users", :index), index_controller("admin/users", :index)],
          routes: [route("admin/users", "index", "get", "/admin/users")]
        )
        expect(doc["paths"]["/admin/users"]["get"]["operationId"]).to eq("admin_users_index")
        expect(doc["x-permittable-controllers"]["admin_users"]["index"]["operationId"]).to eq("admin_users_index_2")
      end

      it "leaves every naturally unique id untouched" do
        doc = described_class.document(
          controllers: [index_controller("admin/users", :index, :show), index_controller("admin_users", :index, :create)],
          routes: [route("admin/users", "index", "get", "/admin/users"),
                   route("admin/users", "show", "get", "/admin/users/{id}"),
                   route("admin_users", "index", "get", "/admin_users"),
                   route("admin_users", "create", "post", "/admin_users")]
        )
        expect(doc["paths"]["/admin/users/{id}"]["get"]["operationId"]).to eq("admin_users_show")
        expect(doc["paths"]["/admin_users"]["post"]["operationId"]).to eq("admin_users_create")
      end

      it "renames a per-slot copy, leaving the operation at the other slots untouched" do
        klass = controller_class { permit_params(:create) { required :name, :string } }
        doc = described_class.document(
          controllers: [klass],
          routes: [route("users", "create", "post", "/users"), route("users", "create", "put", "/users")]
        )
        expect(doc["paths"]["/users"]["post"]["operationId"]).to eq("users_create")
        expect(doc["paths"]["/users"]["put"]["operationId"]).to eq("users_create_put")
      end

      # The invariant, over a generated document that crowds every shape of
      # collision together, rather than over a fixture, which proves only the
      # one document it holds.
      it "never repeats an operationId anywhere in a generated document" do
        controllers = [
          index_controller("admin_users", :index, :index_get, :index_post, "index_2"),
          index_controller("admin/users", :index, :update),
          index_controller("admin/users/v2", :index),
          index_controller("admin/users_v2", :index),
          controller_class(path: "webhooks") { permit_params(:receive) { optional :event, :string } }
        ]
        controllers << controllers.first
        routes = [
          route("admin/users", "index", "get", "/admin/users"),
          route("admin/users", "index", "get", "/admin/users"),
          route("admin/users", "index", "get", "/{locale}/admin/users"),
          route("admin/users", "index", "post", "/admin/users"),
          route("admin/users", "update", "put", "/admin/users/{id}"),
          route("admin/users", "update", "patch", "/admin/users/{id}"),
          route("admin_users", "index", "get", "/admin_users"),
          route("admin_users", "index_get", "get", "/admin_users/all"),
          route("admin/users/v2", "index", "get", "/v2/admin/users"),
          *%w[get post put patch delete].map { |verb| route("webhooks", "receive", verb, "/webhooks") }
        ]
        ids = operation_ids(described_class.document(controllers: controllers, routes: routes))

        expect(ids).to include("admin_users_index", "admin_users_index_get", "admin_users_index_2",
                               "admin_users_v2_index", "webhooks_receive")
        expect(ids.tally.select { |_, count| count > 1 }).to be_empty
      end
    end

    # OpenAPI forbids two path templates that differ only in variable names.
    # One route's own variants were deduped, but two routes could still
    # spell one URL shape two ways, and `scope "(:locale)"` makes that
    # common: its root is `/{locale}` and its `get ":slug"` is `/{slug}`.
    context "with routes whose templates differ only in variable names" do
      def route_set_with(&draw)
        ActionDispatch::Routing::RouteSet.new.tap { |route_set| route_set.draw(&draw) }
      end

      def routes_of(route_set)
        described_class.rails_routes(Struct.new(:routes).new(route_set))
      end

      let(:home) { routed_controller_class("home") { permit_params(:index) { optional :page, :integer } } }
      let(:pages) do
        routed_controller_class("pages") { permit_params(:show, :create) { optional :page, :integer } }
      end

      before do
        stub_const("HomeController", home)
        stub_const("PagesController", pages)
      end

      # pages is passed first: the route set, not the controller list,
      # decides who Rails dispatches `GET /foo` to.
      it "keeps the template Rails dispatches to and lists the route it shadows there" do
        route_set = route_set_with do
          scope("(:locale)") do
            root to: "home#index"
            get ":slug", to: "pages#show"
          end
        end
        expect(route_set.recognize_path("/foo")).to eq(controller: "home", action: "index", locale: "foo")

        doc = described_class.document(controllers: [pages, home], routes: routes_of(route_set))
        expect(doc["paths"].keys).to contain_exactly("/", "/{locale}", "/{locale}/{slug}")
        expect(doc["paths"]["/{locale}"]["get"]["x-permittable-shadows"])
          .to eq([{ "path" => "/{slug}", "controller" => "pages", "action" => "show" }])
      end

      # A constraint on the earlier route makes the later one reachable for
      # the values it rejects, but OpenAPI still holds one of the two.
      it "still emits one template when a constraint lets the shadowed route through" do
        route_set = route_set_with do
          scope("(:locale)", locale: /en|fr/) do
            root to: "home#index"
            get ":slug", to: "pages#show"
          end
        end
        expect(route_set.recognize_path("/en")).to eq(controller: "home", action: "index", locale: "en")
        expect(route_set.recognize_path("/foo")).to eq(controller: "pages", action: "show", slug: "foo")

        doc = described_class.document(controllers: [pages, home], routes: routes_of(route_set))
        expect(doc["paths"].keys).to contain_exactly("/", "/{locale}", "/{locale}/{slug}")
        expect(doc["paths"]["/{locale}"]["get"]["x-permittable-shadows"])
          .to eq([{ "path" => "/{slug}", "controller" => "pages", "action" => "show" }])
      end

      # Rails picks a route by verb before it fills segments, so a POST to
      # `/foo` is not shadowed by a GET root. It shares the path, under the
      # spelling of the route Rails lists first, and keeps its own.
      it "places another verb's route under the shared template, keeping its own spelling visible" do
        route_set = route_set_with do
          scope("(:locale)") do
            root to: "home#index"
            post ":slug", to: "pages#create"
          end
        end
        expect(route_set.recognize_path("/foo", method: :post)).to eq(controller: "pages", action: "create", slug: "foo")

        doc = described_class.document(controllers: [pages, home], routes: routes_of(route_set))
        expect(doc["paths"].keys).to contain_exactly("/", "/{locale}", "/{locale}/{slug}")
        create = doc["paths"]["/{locale}"]["post"]
        expect(create["operationId"]).to eq("pages_create")
        expect(create["x-permittable-path"]).to eq("/{slug}")
        expect(create["parameters"].map { |parameter| parameter["name"] }).to eq(["locale"])
        expect(doc["paths"]["/{locale}"]["get"]).not_to have_key("x-permittable-shadows")
      end

      it "collapses hand-built descriptors the same way, in the order they are given" do
        doc = described_class.document(
          controllers: [pages, home],
          routes: [{ controller: "home", action: "index", verb: "get", path: "/{a}" },
                   { controller: "pages", action: "show", verb: "get", path: "/{b}" }]
        )
        expect(doc["paths"].keys).to eq(["/{a}"])
        expect(doc["paths"]["/{a}"]["get"]["operationId"]).to eq("home_index")
        expect(doc["x-permittable-controllers"]["pages"]).to have_key("show")
      end
    end

    it "defaults info and omits x-permittable-controllers when everything is routed" do
      klass = controller_class { permit_params(:create) { required :name, :string } }
      doc = described_class.document(controllers: [klass],
                                     routes: [{ controller: "users", action: "create", verb: "post", path: "/users" }])
      expect(doc["info"]).to eq("title" => "Permittable contracts", "version" => Permittable::VERSION)
      expect(doc).not_to have_key("x-permittable-controllers")
    end
  end

  # A GET, HEAD or DELETE request carries no body in practice (a client
  # generated from a requestBody on GET either refuses or sends one nothing
  # reads), and Rails reads the contract's fields from the query string.
  describe "an operation under a verb that carries no body" do
    def operation(klass, verb: "GET", path: "/users", action: "index")
      doc = described_class.document(
        controllers: [klass],
        routes: [{ controller: klass.controller_path, action: action, verb: verb, path: path }]
      )
      doc["paths"][path][verb.downcase]
    end

    let(:index) do
      controller_class do
        permit_params(:index) do
          required :q, :string
          optional :page, :integer, in: 1..1000
          array :tags, of: :string
        end
      end
    end

    it "documents the fields as query parameters and sends no requestBody" do
      op = operation(index)
      expect(op).not_to have_key("requestBody")
      expect(op["parameters"]).to eq(
        [
          { "name" => "q", "in" => "query", "required" => true, "schema" => { "type" => "string", "minLength" => 1 } },
          { "name" => "page", "in" => "query", "required" => false,
            "schema" => { "type" => "integer", "minimum" => 1, "maximum" => 1000 } },
          { "name" => "tags[]", "in" => "query", "required" => false,
            "schema" => { "type" => "array", "items" => { "type" => "string" } } }
        ]
      )
    end

    it "omits the default: of a transform: field from its query parameter schema" do
      klass = controller_class do
        permit_params(:index) do
          optional :limit, :string, transform: ->(v) { v.to_i }, default: 25
          optional :sort, :string, default: "id"
        end
      end
      schemas = operation(klass)["parameters"].to_h { |p| [p["name"], p["schema"]] }
      expect(schemas["limit"]).to eq("type" => "string", "x-permittable-transformed" => true)
      expect(schemas["sort"]).to include("default" => "id")
    end

    it "does not require a date query parameter, which a date_select's parts also meet" do
      klass = controller_class { permit_params(:index) { required :on, :date } }
      expect(operation(klass)["parameters"].first).to include("name" => "on", "required" => false)
    end

    it "does the same for HEAD and DELETE, and keeps POST on a body" do
      %w[HEAD DELETE].each { |verb| expect(operation(index, verb: verb)).not_to have_key("requestBody") }
      expect(operation(index, verb: "POST")).to have_key("requestBody")
    end

    it "leaves a field the route's path already carries out of the query" do
      klass = controller_class do
        permit_params(:show) do
          required :id, :integer
          optional :fields, :string
        end
      end
      op = operation(klass, path: "/users/{id}", action: "show")
      expect(op["parameters"].map { |p| [p["name"], p["in"]] }).to eq([%w[id path], %w[fields query]])
    end

    it "documents a flat rooted contract as one deepObject query parameter" do
      klass = controller_class do
        permit_params(:index, root: :filter) { optional :status, :string }
      end
      op = operation(klass)
      expect(op).not_to have_key("requestBody")
      expect(op["parameters"]).to eq(
        [{ "name" => "filter", "in" => "query", "required" => true, "style" => "deepObject", "explode" => true,
           "schema" => { "type" => "object", "properties" => { "status" => { "type" => "string" } },
                         "minProperties" => 1 } }]
      )
    end

    def query_controller(&declaration)
      IntegrationHarness.build_controller do
        include Permittable

        def self.controller_path = "users"
        class_eval(&declaration)
        def index = permitted_params && head(:ok)
      end
    end

    it "refuses an empty deepObject in the schema, since a query string cannot send one" do
      rooted = query_controller { permit_params(:index, root: :filter) { optional :status, :string } }
      schema = operation(rooted)["parameters"].first["schema"]
      expect(TinyJsonSchema.valid?(schema, {})).to be(false)
      expect(TinyJsonSchema.valid?(schema, { "status" => "a" })).to be(true)
      # deepObject serialises {} to nothing: the server sees no `filter`
      expect(IntegrationHarness.dispatch(rooted, :index, method: "GET", query: "").status).to eq(400)
    end

    it "refuses an empty required array in the schema, since a query string cannot send one" do
      listed = query_controller { permit_params(:index) { array :ids, of: :integer, required: true, length: 2..3 } }
      ids = operation(listed)["parameters"].first
      expect([ids["name"], ids["schema"]["minItems"]]).to eq(["ids[]", 2])
      bare = query_controller { permit_params(:index) { array :ids, of: :integer, required: true } }
      schema = operation(bare)["parameters"].first["schema"]
      expect(TinyJsonSchema.valid?(schema, [])).to be(false)
      expect(TinyJsonSchema.valid?(schema, [1])).to be(true)
      expect(IntegrationHarness.dispatch(bare, :index, method: "GET", query: "").status).to eq(422)
      none = query_controller { permit_params(:index) { array :ids, of: :integer, required: true, length: 0..0 } }
      expect(operation(none)["parameters"].first["schema"]).not_to include("minItems" => 1)
      optional = query_controller { permit_params(:index) { array :ids, of: :integer } }
      expect(operation(optional)["parameters"].first["schema"]).not_to have_key("minItems")
    end

    it "keeps today's body, flagged, when a field cannot be a query parameter" do
      klass = controller_class do
        permit_params(:index) do
          optional :q, :string
          optional(:range) { optional :from, :date }
        end
      end
      op = operation(klass)
      expect(op["x-permittable-query-unrepresentable"]).to be(true)
      expect(op).to have_key("requestBody")
      expect(op).not_to have_key("parameters")
    end

    it "emits no body when every field is the path's" do
      klass = controller_class { permit_params(:show) { required :id, :integer } }
      op = operation(klass, path: "/users/{id}", action: "show")
      expect(op.keys).to eq(%w[operationId parameters responses])
    end

    it "leaves operations with no verb (x-permittable-controllers) as they were" do
      doc = described_class.document(controllers: [index])
      expect(doc["x-permittable-controllers"]["users"]["index"]).to have_key("requestBody")
    end
  end

  describe ".rails_routes" do
    # One GET route to e#v whose path.spec is `spec`, Journey-shaped.
    def app_with_spec(spec)
      path = Struct.new(:spec).new(spec)
      route = Struct.new(:requirements, :verb, :path).new({ controller: "e", action: "v" }, "GET", path)
      Struct.new(:routes).new(Struct.new(:routes).new([route]))
    end

    it "extracts controller/action/verb/path descriptors from a Journey-shaped route set" do
      journey_route = Struct.new(:requirements, :verb, :path)
      journey_path = Struct.new(:spec)
      route_set = Struct.new(:routes).new(
        [
          journey_route.new({ controller: "users", action: "show" }, "GET", journey_path.new("/users/:id(.:format)")),
          journey_route.new({ controller: "users", action: "create" }, "POST", journey_path.new("/users(.:format)")),
          journey_route.new({}, "GET", journey_path.new("/rails/info")), # internal — skipped
          journey_route.new({}, "", journey_path.new("/sidekiq")) # mounted engine — skipped
        ]
      )
      app = Struct.new(:routes).new(route_set)
      expect(described_class.rails_routes(app)).to eq(
        [
          { controller: "users", action: "show", verb: "get", path: "/users/{id}", route: 0 },
          { controller: "users", action: "create", verb: "post", path: "/users", route: 1 }
        ]
      )
    end

    it "emits one descriptor per verb, so a route answering several is documented for all of them" do
      journey_route = Struct.new(:requirements, :verb, :path)
      journey_path = Struct.new(:spec)
      route_set = Struct.new(:routes).new(
        [journey_route.new({ controller: "users", action: "update" }, "PATCH|PUT",
                           journey_path.new("/users/:id(.:format)"))]
      )
      app = Struct.new(:routes).new(route_set)
      expect(described_class.rails_routes(app)).to eq(
        [
          { controller: "users", action: "update", verb: "patch", path: "/users/{id}", route: 0 },
          { controller: "users", action: "update", verb: "put", path: "/users/{id}", route: 0 }
        ]
      )
    end

    it "expands a via: :all route into every verb it answers, instead of dropping it" do
      # `match "hooks", to: "webhooks#receive", via: :all` has an EMPTY verb.
      # Skipping it hid a body-accepting action from the audit entirely.
      journey_route = Struct.new(:requirements, :verb, :path)
      journey_path = Struct.new(:spec)
      route_set = Struct.new(:routes).new(
        [journey_route.new({ controller: "webhooks", action: "receive" }, "", journey_path.new("/hooks(.:format)"))]
      )
      app = Struct.new(:routes).new(route_set)
      expect(described_class.rails_routes(app)).to eq(
        %w[get post put patch delete].map do |verb|
          { controller: "webhooks", action: "receive", verb: verb, path: "/hooks", route: 0 }
        end
      )
    end

    it "templates a wildcard segment too, so the path stays a valid OpenAPI template" do
      journey_route = Struct.new(:requirements, :verb, :path)
      journey_path = Struct.new(:spec)
      route_set = Struct.new(:routes).new(
        [
          journey_route.new({ controller: "files", action: "show" }, "GET",
                            journey_path.new("/files/*rest(.:format)")),
          journey_route.new({ controller: "files", action: "nested" }, "GET",
                            journey_path.new("/files/:bucket/*path(.:format)"))
        ]
      )
      app = Struct.new(:routes).new(route_set)
      expect(described_class.rails_routes(app)).to eq(
        [
          { controller: "files", action: "show", verb: "get", path: "/files/{rest}", route: 0 },
          { controller: "files", action: "nested", verb: "get", path: "/files/{bucket}/{path}", route: 1 }
        ]
      )
    end

    # Rails hands a request to the FIRST route matching its path and verb, so
    # a later route is never reached for that pair. Describing it anyway put
    # a phantom row in the audit and let the export document an operation
    # where Rails dispatches another.
    context "when routes overlap" do
      it "leaves a via: :all route only the verbs no earlier route answers on its path" do
        app = rails_app do
          get "hooks", to: "webhooks#index"
          match "hooks", to: "webhooks#receive", via: :all
        end
        expect(described_class.rails_routes(app)).to eq(
          [{ controller: "webhooks", action: "index", verb: "get", path: "/hooks", route: 0 }] +
          %w[post put patch delete].map do |verb|
            { controller: "webhooks", action: "receive", verb: verb, path: "/hooks", route: 1 }
          end
        )
      end

      it "drops a later explicit route that an earlier via: :all route already answers" do
        app = rails_app do
          match "hooks", to: "webhooks#receive", via: :all
          get "hooks", to: "webhooks#index"
        end
        expect(described_class.rails_routes(app).map { |r| [r[:action], r[:verb]] })
          .to eq(%w[get post put patch delete].map { |verb| ["receive", verb] })
      end

      it "keeps only the first route to a path and verb, whatever action the others name" do
        app = rails_app do
          post "users", to: "users#create"
          post "users", to: "users#create"
          post "users", to: "signups#create"
        end
        expect(described_class.rails_routes(app))
          .to eq([{ controller: "users", action: "create", verb: "post", path: "/users", route: 0 }])
      end

      # `/posts` is the earlier route's; `/{locale}/posts` is still the
      # optional scope's, since no earlier route answers it.
      it "compares the concrete paths an optional segment expands to" do
        app = rails_app do
          get "posts", to: "home#index"
          scope("(:locale)") { get "posts", to: "posts#index" }
        end
        expect(described_class.rails_routes(app)).to eq(
          [{ controller: "home", action: "index", verb: "get", path: "/posts", route: 0 },
           { controller: "posts", action: "index", verb: "get", path: "/{locale}/posts", route: 1 }]
        )
      end

      # A constrained route answers only what its constraint lets through and
      # passes the rest on to the routes behind it, so it hides nothing.
      # Hiding a reachable route would be a false pass in the audit gate.
      it "keeps a route behind one with a segment constraint on the same template" do
        app = rails_app do
          get "posts/:id", to: "posts#show", constraints: { id: /\d+/ }
          get "posts/:id", to: "posts#by_slug"
        end
        expect(described_class.rails_routes(app).map { |r| [r[:action], r[:path]] })
          .to eq([%w[show /posts/{id}], %w[by_slug /posts/{id}]])
      end

      it "keeps a route behind one with a subdomain constraint" do
        app = rails_app do
          get "dashboard", to: "api/dashboards#show", constraints: { subdomain: "api" }
          get "dashboard", to: "dashboards#show"
        end
        expect(described_class.rails_routes(app).map { |r| r[:controller] }).to eq(%w[api/dashboards dashboards])
      end

      it "keeps a route behind one wrapped in a constraint object or a lambda" do
        admin = Class.new { def self.matches?(_request) = true }
        app = rails_app do
          constraints(admin) { post "settings", to: "admin/settings#update" }
          post "settings", to: "settings#update", constraints: ->(_request) { true }
          post "settings", to: "fallback#update"
        end
        expect(described_class.rails_routes(app).map { |r| r[:controller] })
          .to eq(%w[admin/settings settings fallback])
      end

      # A glob always carries Rails's own non-greedy requirement, which
      # narrows nothing: the glob route still answers every request it
      # matches, and the duplicate behind it is never reached.
      it "still lets an unconstrained glob route hide a duplicate behind it" do
        app = rails_app do
          get "files/*rest", to: "files#show"
          get "files/*rest", to: "files#download"
        end
        expect(described_class.rails_routes(app).map { |r| r[:action] }).to eq(["show"])
      end

      # Only identical templates are compared. Templates that differ, even
      # only in a variable's name, are both kept rather than guessed at.
      it "keeps both routes when their templates differ, even if one URL could reach either" do
        app = rails_app do
          get "users/:id", to: "users#show", constraints: { id: /\d+/ }
          get "users/:slug", to: "users#by_slug"
        end
        expect(described_class.rails_routes(app).map { |r| r[:action] }).to eq(%w[show by_slug])
      end
    end

    # A real route set rather than a Journey-shaped Struct: the bug was in
    # the spec strings Rails actually generates, so the test reads those.
    context "with optional segments" do
      def app_with(&draw)
        route_set = ActionDispatch::Routing::RouteSet.new
        route_set.draw(&draw)
        Struct.new(:routes).new(route_set)
      end

      it "expands an optional scope into the path without it and the path with it" do
        app = app_with { scope("(:locale)") { resources :posts, only: %i[index show] } }
        expect(described_class.rails_routes(app)).to eq(
          [
            { controller: "posts", action: "index", verb: "get", path: "/posts", route: 0 },
            { controller: "posts", action: "index", verb: "get", path: "/{locale}/posts", route: 0 },
            { controller: "posts", action: "show", verb: "get", path: "/posts/{id}", route: 1 },
            { controller: "posts", action: "show", verb: "get", path: "/{locale}/posts/{id}", route: 1 }
          ]
        )
      end

      it "expands nested optional groups recursively" do
        app = app_with { get "archive(/:year(/:month))", to: "archive#show" }
        expect(described_class.rails_routes(app).map { |r| r[:path] })
          .to eq(["/archive", "/archive/{year}", "/archive/{year}/{month}"])
      end

      it "keeps an optional root scope a valid path" do
        app = app_with { scope("(:locale)") { root to: "home#index" } }
        expect(described_class.rails_routes(app).map { |r| r[:path] }).to eq(["/", "/{locale}"])
      end

      # Unconstrained, `x(/:a)(/:b)` with one segment present is matched as
      # :a — the :b-only variant is the same URL shape under another name,
      # and OpenAPI forbids two templates that differ only in their variable
      # names.
      it "drops a variant that coincides with one already emitted" do
        app = app_with { get "x(/:a)(/:b)", to: "x#y" }
        expect(described_class.rails_routes(app).map { |r| r[:path] })
          .to eq(["/x", "/x/{a}", "/x/{a}/{b}"])
      end

      # Order is part of the contract: it is the order the document lists the
      # paths in. (It no longer decides operationIds: the dedupe ranks the
      # shallowest path first itself, so `/posts` is `posts_create`.)
      # Each group reads absent-before-present, outer groups before inner, and
      # the order does not change which coinciding variant survives
      # (`/p/{q}`, not `/p/{s}`).
      it "emits the path without each optional segment first, at every nesting level" do
        app = app_with { get "(:l)/p(/:q(/:r))(/:s)", to: "m#n" }
        expect(described_class.rails_routes(app).map { |r| r[:path] }).to eq(
          ["/p", "/p/{q}", "/p/{q}/{r}", "/p/{q}/{r}/{s}",
           "/{l}/p", "/{l}/p/{q}", "/{l}/p/{q}/{r}", "/{l}/p/{q}/{r}/{s}"]
        )
      end

      it "exports a document with no parentheses and every templated variable declared" do
        klass = controller_class(path: "posts") { permit_params(:create) { required :title, :string } }
        app = app_with do
          scope("(:locale)") { resources :posts, only: :create }
          get "archive(/:year(/:month))", to: "posts#create"
        end
        doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))

        expect(doc["paths"].keys).to contain_exactly(
          "/posts", "/{locale}/posts", "/archive", "/archive/{year}", "/archive/{year}/{month}"
        )
        expect(doc["paths"].keys.grep(/[()]/)).to be_empty
        doc["paths"].each do |path, operations|
          variables = path.scan(/\{(\w+)\}/).flatten
          operations.each_value do |operation|
            declared = operation.fetch("parameters", []).select { |p| p["in"] == "path" }
            expect(declared.map { |p| p["name"] }).to match_array(variables), "#{path} declares #{declared.inspect}"
            expect(declared).to all(include("required" => true))
          end
        end
      end

      # What Rails dispatches is the claim, so these ask the router first.
      context "where Rails decides which variant a URL is" do
        before { stub_const("XController", Class.new(ActionController::Metal)) }

        def paths_of(app)
          described_class.rails_routes(app).map { |r| r[:path] }
        end

        # With `a: /\d+/`, `/x/foo` fails :a and Rails binds it as :b, so the
        # :b-only variant is a real URL. OpenAPI still holds one of the two
        # templates; the one Rails tries first is kept, and the other is
        # named on it rather than dropped without a trace.
        it "lists a same-shape variant that a constraint keeps reachable on the variant Rails tries first" do
          app = app_with { get "x(/:a)(/:b)", to: "x#y", constraints: { a: /\d+/ } }
          expect(app.routes.recognize_path("/x/1")).to eq(controller: "x", action: "y", a: "1")
          expect(app.routes.recognize_path("/x/foo")).to eq(controller: "x", action: "y", b: "foo")

          descriptors = described_class.rails_routes(app)
          expect(descriptors.map { |r| r[:path] }).to eq(["/x", "/x/{a}", "/x/{a}/{b}"])
          expect(descriptors.to_h { |r| [r[:path], r[:shadows]] })
            .to eq("/x" => nil, "/x/{a}" => ["/x/{b}"], "/x/{a}/{b}" => nil)

          klass = routed_controller_class("x") { permit_params(:y) { optional :page, :integer } }
          stub_const("XController", klass)
          doc = described_class.document(controllers: [klass], routes: descriptors)
          expect(doc["paths"]["/x/{a}"]["get"]["x-permittable-shadows"])
            .to eq([{ "path" => "/x/{b}", "controller" => "x", "action" => "y" }])
        end

        it "lists nothing when the parameters' constraints cannot tell the variants apart" do
          app = app_with { get "x(/:a)(/:b)", to: "x#y", constraints: { a: /\d+/, b: /\d+/ } }
          expect(app.routes.recognize_path("/x/1")).to eq(controller: "x", action: "y", a: "1")
          expect(described_class.rails_routes(app)).to all(satisfy { |r| !r.key?(:shadows) })
        end

        # `/x/new` is :a = "new" to Rails: an optional parameter ahead of an
        # optional literal takes the literal's text, so the literal-only
        # variant documented a URL that never reaches the action that way.
        it "drops a literal variant that Rails binds to an earlier optional parameter" do
          app = app_with { get "x(/:a)(/new)", to: "x#y" }
          expect(app.routes.recognize_path("/x/new")).to eq(controller: "x", action: "y", a: "new")
          expect(paths_of(app)).to eq(["/x", "/x/{a}", "/x/{a}/new"])
        end

        it "keeps that literal variant when the parameter's constraint rejects the literal" do
          app = app_with { get "x(/:a)(/new)", to: "x#y", constraints: { a: /\d+/ } }
          expect(app.routes.recognize_path("/x/new")).to eq(controller: "x", action: "y")
          expect(paths_of(app)).to eq(["/x", "/x/new", "/x/{a}", "/x/{a}/new"])
        end

        # The literal first: Rails tries it before the parameter, so both
        # variants are reachable and both are distinct OpenAPI templates.
        it "keeps a literal variant that comes before the parameter" do
          app = app_with { get "x(/new)(/:a)", to: "x#y" }
          expect(app.routes.recognize_path("/x/new")).to eq(controller: "x", action: "y")
          expect(app.routes.recognize_path("/x/foo")).to eq(controller: "x", action: "y", a: "foo")
          expect(paths_of(app)).to eq(["/x", "/x/{a}", "/x/new", "/x/new/{a}"])
        end

        # Rails normalizes a request path before it matches one: the path
        # starts with a slash, and every run of slashes is squeezed to one.
        # An absent group at the start of a route can leave a variant that
        # no request is: `/(:locale)(/:theme)` without :locale is
        # `//{theme}`, and `(/:locale(/:region))` with nothing present is
        # empty. Each path documented must reach the action with exactly the
        # parameters it names.
        {
          'scope "(:locale)" { scope "(:theme)" { get "" } }' => [
            proc { scope("(:locale)") { scope("(:theme)") { get "", to: "x#y" } } },
            ["/", "/{locale}", "/{locale}/{theme}"]
          ],
          'scope "(:locale)" { get "(:page)" }' => [
            proc { scope("(:locale)") { get "(:page)", to: "x#y" } }, ["/", "/{locale}", "/{locale}/{page}"]
          ],
          'get "(:a)(/:b)"' => [proc { get "(:a)(/:b)", to: "x#y" }, ["/", "/{a}", "/{a}/{b}"]],
          'get "(:locale)(/:page)"' => [proc { get "(:locale)(/:page)", to: "x#y" }, ["/", "/{locale}", "/{locale}/{page}"]],
          'get "(:locale(/:region))"' => [proc { get "(:locale(/:region))", to: "x#y" }, ["/{locale}", "/{locale}/{region}"]],
          'get "(:a)(.:b)"' => [proc { get "(:a)(.:b)", to: "x#y" }, ["/{a}", "/{a}.{b}"]]
        }.each do |drawn, (draw, paths)|
          it "documents only the paths Rails dispatches as documented for #{drawn}" do
            app = app_with(&draw)
            expect(paths_of(app)).to eq(paths)
            paths.each do |path|
              names = path.scan(/\{(\w+)\}/).flatten
              url = path.gsub(/\{(\w+)\}/) { "#{Regexp.last_match(1)}-value" }
              expect(app.routes.recognize_path(url))
                .to eq(controller: "x", action: "y", **names.to_h { |name| [name.to_sym, "#{name}-value"] })
            end
          end
        end

        # `GET //dark` is `GET /dark` to Rails, which :locale takes first, so
        # the `//{theme}` variant documented a parameter never bound. With a
        # constraint turning "dark" away from :locale, the URL reaches no
        # route at all: it is dropped, not listed as a variant the
        # constraint keeps reachable.
        it "drops the variant an absent leading group leaves with two slashes in a row" do
          app = app_with { scope("(:locale)") { scope("(:theme)") { get "", to: "x#y" } } }
          expect(app.routes.recognize_path("//dark")).to eq(controller: "x", action: "y", locale: "dark")
          expect(paths_of(app)).not_to include("//{theme}")

          constrained = app_with { get "(:locale)(/:theme)", to: "x#y", constraints: { locale: /en|fr/ } }
          expect(constrained.routes.recognize_path("/en")).to eq(controller: "x", action: "y", locale: "en")
          expect { constrained.routes.recognize_path("//dark") }.to raise_error(ActionController::RoutingError)
          expect(described_class.rails_routes(constrained).map { |r| [r[:path], r[:shadows]] })
            .to eq([["/", nil], ["/{locale}", nil], ["/{locale}/{theme}", nil]])
        end

        # The route's whole path is one optional group, so with it absent
        # nothing is left, and Rails does not answer `GET /` here. A route
        # whose absent groups leave a bare slash does answer it.
        it "documents / only for a route that answers it" do
          app = app_with { get "(:locale(/:region))", to: "x#y" }
          expect { app.routes.recognize_path("/") }.to raise_error(ActionController::RoutingError)
          expect(paths_of(app)).not_to include("/")

          rooted = app_with { get "(:locale)(/:region)", to: "x#y" }
          expect(rooted.routes.recognize_path("/")).to eq(controller: "x", action: "y")
          expect(paths_of(rooted)).to include("/")
        end
      end

      # Reading `route.path.spec.to_s` back as a string threw away what
      # Journey had parsed: an escaped parenthesis is part of a literal in
      # the tree, but prints as a bare one. Rails' own DSL escapes a
      # backslash before parsing, so `get "esc\\(v\\)"` is a group to Rails
      # too; the parser reaches the literal form for any route built from a
      # Journey pattern directly.
      it "reads an escaped parenthesis in the parsed route as a literal, not a group" do
        app = app_with_spec(ActionDispatch::Journey::Parser.parse("/esc\\(v\\)(.:format)"))
        expect(described_class.rails_routes(app).map { |r| r[:path] }).to eq(["/esc(v)"])
      end

      # The DSL escapes "|", so only a parsed pattern has one; Journey allows
      # it only inside a group, which still may be absent.
      it "reads an alternation in the parsed route as its alternatives, in order" do
        app = app_with_spec(ActionDispatch::Journey::Parser.parse("/x/(a|b)(.:format)"))
        expect(described_class.rails_routes(app).map { |r| r[:path] }).to eq(["/x/", "/x/b", "/x/a"])
      end

      it "templates a wildcard inside an optional group" do
        app = app_with { get "files(/*path)", to: "files#show" }
        expect(described_class.rails_routes(app).map { |r| r[:path] }).to eq(["/files", "/files/{path}"])
      end

      it "follows Rails' own reading of a backslash drawn through the DSL" do
        stub_const("EController", Class.new(ActionController::Metal))
        app = app_with { get "esc\\(v\\)", to: "e#v" }
        expect(app.routes.recognize_path("/esc%5C")).to eq(controller: "e", action: "v")
        expect(described_class.rails_routes(app).map { |r| r[:path] }).to eq(["/esc%5C", "/esc%5Cv%5C"])
      end

      # One route, two verbs: the variants are the same for both, so they are
      # worked out once. The order is verb by verb, as before, because
      # operationId numbering follows it.
      it "expands each route once, before splitting it by verb" do
        app = app_with { match "x(/:a)", to: "x#y", via: %i[patch put] }
        expect(described_class).to receive(:optional_variants).once.and_call_original
        expect(described_class.rails_routes(app).map { |r| [r[:verb], r[:path]] })
          .to eq([%w[patch /x], %w[patch /x/{a}], %w[put /x], %w[put /x/{a}]])
      end
    end

    # A Journey-shaped Struct may carry its spec as a plain string. It is
    # read with Journey's escapes, and a parenthesis with no partner is an
    # error rather than a silently truncated path.
    context "with a spec given as a string" do
      def paths_for(spec)
        described_class.rails_routes(app_with_spec(spec)).map { |r| r[:path] }
      end

      it "expands groups and honours escaped parentheses" do
        expect(paths_for("/a(/:b)(.:format)")).to eq(["/a", "/a/{b}"])
        expect(paths_for("/esc\\(v\\)(.:format)")).to eq(["/esc(v)"])
      end

      it "refuses an unbalanced parenthesis instead of truncating the path" do
        expect { paths_for("/un)matched(.:format)") }.to raise_error(ArgumentError, %r{/un\)matched})
        expect { paths_for("/un(matched(.:format)") }.to raise_error(ArgumentError, %r{/un\(matched})
      end
    end

    # An engine mounted in the app answers requests under its mount point, so
    # its routes are the app's. Real Rails::Engine classes and real route
    # sets, as `mount` builds them.
    describe "mounted engines" do
      # A named engine class (a mount needs a railtie name) whose routes are
      # drawn from `draw`. The root is pinned so Rails does not go looking.
      def engine(name, &draw)
        klass = Class.new(Rails::Engine) { def self.find_root(_from) = Pathname.new(Dir.tmpdir) }
        stub_const(name, klass)
        klass.routes.draw(&draw)
        klass
      end

      def paths_of(app, **options)
        described_class.rails_routes(app, **options).map { |r| [r[:controller], r[:action], r[:verb], r[:path]] }
      end

      before(:all) do
        require "rails/engine"
      rescue LoadError
        skip "railties is not available in this bundle"
      end

      it "prefixes the engine's paths with the mount's" do
        billing = engine("BillingEngine") { post "refunds", to: "refunds#create" }
        app = rails_app { mount billing => "/billing" }
        expect(paths_of(app)).to eq([["refunds", "create", "post", "/billing/refunds"]])
      end

      it "tags a route reached through a mount with [mount, route], an app route with its index" do
        billing = engine("BillingEngine") do
          get "a", to: "a#index"
          get "b", to: "b#index"
        end
        app = rails_app do
          get "x", to: "x#index"
          mount billing => "/billing"
        end
        expect(described_class.rails_routes(app).map { |r| r[:route] }).to eq([0, [1, 0], [1, 1]])
      end

      it "names the defaults of an engine route and of the mount it is reached through" do
        billing = engine("BillingEngine") do
          post "refunds", to: "refunds#create", defaults: { kind: "x" }
          post "plain", to: "refunds#create"
        end
        app = rails_app { mount billing => "/billing", defaults: { region: "eu" } }
        routes = described_class.rails_routes(app)
        expect(routes.map { |r| [r[:path], r[:defaults]] })
          .to eq([["/billing/refunds", %w[region kind]], ["/billing/plain", %w[region]]])

        refunds = controller_class(path: "refunds") do
          permit_params(:create) do
            required :kind, :string
            required :region, :string
            optional :name, :string
          end
        end
        doc = described_class.document(controllers: [refunds], routes: routes)
        body = ->(path) { doc["paths"][path]["post"]["requestBody"]["content"]["application/json"]["schema"] }
        expect(body.call("/billing/refunds")["properties"].keys).to eq(%w[name])
        expect(body.call("/billing/plain")["properties"].keys).to eq(%w[kind name])
        expect(body.call("/billing/plain")["required"]).to eq(%w[kind])
      end

      it "keeps an engine mounted twice apart" do
        billing = engine("BillingEngine") { post "refunds", to: "refunds#create" }
        app = rails_app do
          mount billing => "/billing", as: :one
          mount billing => "/invoicing", as: :two
        end
        found = described_class.rails_routes(app)
        expect(found.map { |r| r[:path] }).to eq(%w[/billing/refunds /invoicing/refunds])
        expect(found.map { |r| r[:route] }.uniq.length).to eq(2)
      end

      it "joins an engine mounted at / without doubling the slash" do
        billing = engine("BillingEngine") do
          root to: "home#index"
          get "refunds", to: "refunds#index"
        end
        app = rails_app { mount billing => "/" }
        expect(paths_of(app).map(&:last)).to eq(%w[/ /refunds])
      end

      it "gives an engine's root route the mount's own path" do
        billing = engine("BillingEngine") { root to: "home#index" }
        app = rails_app { mount billing => "/billing" }
        expect(paths_of(app).map(&:last)).to eq(["/billing"])
      end

      it "expands a mount under an optional scope like any route" do
        billing = engine("BillingEngine") { post "refunds", to: "refunds#create" }
        app = rails_app { scope("(:locale)") { mount billing => "/billing" } }
        expect(paths_of(app).map(&:last)).to eq(%w[/billing/refunds /{locale}/billing/refunds])
      end

      it "templates a dynamic mount point and keeps its constraint" do
        billing = engine("BillingEngine") { get "refunds", to: "refunds#index" }
        app = rails_app { mount billing => ":tenant", constraints: { tenant: /\d+/ } }
        expect(paths_of(app).map(&:last)).to eq(["/{tenant}/refunds"])
      end

      it "follows an engine mounted in an engine, with a nested route id" do
        inner = engine("InnerEngine") { get "deep", to: "deep#index" }
        outer = engine("OuterEngine") do
          get "shallow", to: "shallow#index"
          mount inner => "/inner"
        end
        app = rails_app do
          get "x", to: "x#index"
          mount outer => "/outer"
        end
        found = described_class.rails_routes(app)
        expect(found.map { |r| r[:path] }).to eq(%w[/x /outer/shallow /outer/inner/deep])
        expect(found.last[:route]).to eq([1, 1, 0])
      end

      it "stops at an engine that mounts itself" do
        cyclic = engine("CyclicEngine") { get "ping", to: "ping#index" }
        cyclic.routes.draw do
          get "ping", to: "ping#index"
          mount CyclicEngine => "/again", as: :again
        end
        app = rails_app { mount cyclic => "/c" }
        expect(paths_of(app).map(&:last)).to eq(["/c/ping"])
      end

      # Rails tries the routes in order with the mount standing where it is
      # drawn: an app route ahead of the mount answers before the engine is
      # asked, and an engine route that matches answers the request, so an app
      # route behind it is never reached. Only an engine with no route for the
      # request passes it on (X-Cascade).
      describe "shadowing across the app and a mounted engine" do
        let(:billing_engine) { engine("BillingEngine") { post "refunds", to: "refunds#create" } }

        it "lets an app route ahead of the mount answer, and the engine's behind it be dropped" do
          billing = billing_engine
          app = rails_app do
            post "billing/refunds", to: "legacy#create"
            mount billing => "/billing"
          end
          expect(paths_of(app)).to eq([%w[legacy create post /billing/refunds]])
        end

        it "lets an engine route answer, and an app route behind the mount be dropped" do
          billing = billing_engine
          app = rails_app do
            mount billing => "/billing"
            post "billing/refunds", to: "late#create"
          end
          expect(paths_of(app)).to eq([%w[refunds create post /billing/refunds]])
        end

        it "keeps an app route behind the mount when the engine has no route for its path" do
          billing = billing_engine
          app = rails_app do
            mount billing => "/billing"
            post "billing/other", to: "late#create"
          end
          expect(paths_of(app).map(&:last)).to eq(%w[/billing/refunds /billing/other])
        end

        it "keeps both when the mount is constrained and so passes some requests on" do
          billing = billing_engine
          app = rails_app do
            mount billing => "/billing", constraints: { subdomain: "api" }
            post "billing/refunds", to: "late#create"
          end
          expect(paths_of(app)).to eq([%w[refunds create post /billing/refunds],
                                       %w[late create post /billing/refunds]])
        end

        it "keeps both when the engine's own route is constrained" do
          constrained = engine("ConstrainedEngine") { post "refunds", to: "refunds#create", constraints: { subdomain: "api" } }
          app = rails_app do
            mount constrained => "/billing"
            post "billing/refunds", to: "late#create"
          end
          expect(paths_of(app).map(&:first)).to eq(%w[refunds late])
        end

        # The export placed the slot by the order of `controllers:`, which is
        # load order, so the document named whichever controller came first.
        describe "in the export" do
          let(:engine_controller) do
            controller_class(path: "refunds") { permit_params(:create) { optional :amount, :integer } }
          end
          let(:app_controller) do
            controller_class(path: "legacy") { permit_params(:create) { optional :note, :string } }
          end

          def operation_at_slot(app, controllers)
            doc = described_class.document(controllers: controllers, routes: described_class.rails_routes(app))
            doc["paths"]["/billing/refunds"]["post"]["operationId"]
          end

          it "names the app route that comes first, whichever controller is listed first" do
            billing = billing_engine
            app = rails_app do
              post "billing/refunds", to: "legacy#create"
              mount billing => "/billing"
            end
            expect(operation_at_slot(app, [engine_controller, app_controller])).to eq("legacy_create")
            expect(operation_at_slot(app, [app_controller, engine_controller])).to eq("legacy_create")
          end

          it "names the engine route that comes first, whichever controller is listed first" do
            billing = billing_engine
            app = rails_app do
              mount billing => "/billing"
              post "billing/refunds", to: "legacy#create"
            end
            expect(operation_at_slot(app, [engine_controller, app_controller])).to eq("refunds_create")
            expect(operation_at_slot(app, [app_controller, engine_controller])).to eq("refunds_create")
          end
        end
      end

      # The mount's own path is matched first, unanchored, and the first
      # variant of an optional segment that fits wins; Rails never goes back
      # into the mount for another variant when the engine has no route. So
      # under `scope "(:locale)"` a mount at "/" takes /posts as the locale
      # "posts", and the engine's /posts is never reached without a locale.
      describe "a mount that ends in an optional segment" do
        let(:blog_engine) do
          engine("BlogEngine") do
            root to: "posts#home"
            get "posts", to: "posts#index"
            post "posts", to: "posts#create"
            get "archive(/:year)", to: "posts#archive"
            get "posts/:id", to: "posts#show"
          end
        end

        def listed(app)
          described_class.rails_routes(app).map { |r| "#{r[:verb]} #{r[:path]} #{r[:action]}" }
        end

        it "documents only the paths that carry the segment, but still the engine's root" do
          blog = blog_engine
          app = rails_app { scope("(:locale)") { mount blog => "/" } }
          expect(listed(app)).to eq(
            ["get / home", "get /{locale} home",
             "get /{locale}/posts index", "post /{locale}/posts create",
             "get /{locale}/archive archive", "get /{locale}/archive/{year} archive",
             "get /{locale}/posts/{id} show"]
          )
        end

        it "does the same for a mount point that ends in a group" do
          blog = blog_engine
          app = rails_app { mount blog => "/m(/:slug)", as: :m }
          expect(listed(app)).to eq(
            ["get /m home", "get /m/{slug} home",
             "get /m/{slug}/posts index", "post /m/{slug}/posts create",
             "get /m/{slug}/archive archive", "get /m/{slug}/archive/{year} archive",
             "get /m/{slug}/posts/{id} show"]
          )
        end

        it "keeps both variants when the segment is not the mount's last" do
          blog = blog_engine
          app = rails_app { scope("(:locale)") { mount blog => "/blog" } }
          expect(listed(app)).to include("get /blog/posts index", "get /{locale}/blog/posts index",
                                         "get /blog/posts/{id} show", "get /{locale}/blog/posts/{id} show")
        end

        it "keeps both variants when a constraint stops the segment taking an engine's path" do
          blog = blog_engine
          app = rails_app { scope("(:locale)", locale: /en|fr/) { mount blog => "/" } }
          expect(listed(app)).to include("get /posts index", "get /{locale}/posts index",
                                         "post /posts create", "get /posts/{id} show")
        end

        it "judges each mount of a nest against the mounts above it" do
          inner = engine("DeepEngine") { get "deep", to: "deep#index" }
          outer = engine("WrapEngine") { mount inner => "/inner(/:slug)", as: :inner }
          app = rails_app { scope("(:locale)") { mount outer => "/" } }
          expect(listed(app)).to eq(["get /{locale}/inner/{slug}/deep index"])
        end
      end

      # An engine route whose groups can all be absent, `(:locale(/:region))`,
      # has no path of its own for the nothing-present variant: Rails does not
      # answer the mount's own path with it. Joined onto the mount's tokens
      # that empty variant read as the mount path itself, a phantom route.
      describe "an engine route whose groups can all be absent" do
        def status_of(app, verb, path)
          Rack::MockRequest.new(app.routes).request(verb, path).status
        end

        def dispatched?(app, verb, path)
          status_of(app, verb, path)
          true
        rescue ActionDispatch::MissingController, ActionController::RoutingError, AbstractController::ActionNotFound
          # the route matched; the controller or action is not defined in this spec
          # (which error is Rails' version's, or that of an earlier spec's controller)
          true
        end

        it "documents no path for the mount point itself (mounted at /)" do
          eng = engine("LocaleEngine") { post "(:locale(/:region))", to: "home#create" }
          app = rails_app { mount eng => "/" }
          expect(status_of(app, "POST", "/")).to eq(404)
          expect(paths_of(app).map(&:last)).to eq(%w[/{locale} /{locale}/{region}])
        end

        it "documents no path for the mount point itself (mounted at /m)" do
          eng = engine("LocaleEngine") { get "(:locale(/:region))", to: "home#show" }
          app = rails_app { mount eng => "/m" }
          expect(status_of(app, "GET", "/m")).to eq(404)
          expect(dispatched?(app, "GET", "/m/en")).to be(true)
          expect(paths_of(app).map(&:last)).to eq(%w[/m/{locale} /m/{locale}/{region}])
        end

        it "leaves the route out of the export's paths for the mount point" do
          eng = engine("LocaleEngine") { post "(:locale(/:region))", to: "home#create" }
          klass = controller_class(path: "home") { permit_params(:create) { optional :name, :string } }
          app = rails_app { mount eng => "/" }
          doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))
          expect(doc["paths"].keys).to eq(%w[/{locale} /{locale}/{region}])
        end

        it "still drops the variant a leading absent group leaves with two slashes" do
          eng = engine("LocaleEngine") { get "(:locale)(/:theme)", to: "home#show" }
          app = rails_app { mount eng => "/" }
          expect(paths_of(app).map(&:last)).to eq(%w[/ /{locale} /{locale}/{theme}])
        end
      end

      # The same name in the mount and in an engine route is one template
      # variable named twice; OpenAPI forbids two parameters with one name
      # and location, so it is declared once.
      describe "a parameter name shared by the mount and an engine route" do
        it "declares the path parameter once" do
          eng = engine("SharedEngine") { get ":id", to: "things#show" }
          klass = controller_class(path: "things") { permit_params(:show) { optional :q, :string } }
          app = rails_app { mount eng, at: "/t/:id" }
          doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))
          expect(doc["paths"].keys).to eq(["/t/{id}/{id}"])
          expect(doc["paths"]["/t/{id}/{id}"]["get"]["parameters"].map { |p| p.values_at("name", "in") })
            .to eq([%w[id path], %w[q query]])
        end

        it "declares each distinct name once, in the order the path names them" do
          eng = engine("SharedEngine") { get ":id/:other", to: "things#show" }
          klass = controller_class(path: "things") { permit_params(:show) { optional :q, :string } }
          app = rails_app { mount eng, at: "/t/:id" }
          doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))
          expect(doc["paths"]["/t/{id}/{id}/{other}"]["get"]["parameters"].map { |p| p["name"] })
            .to eq(%w[id other q])
        end
      end

      # A mount's `via:` limits the verbs it hands to the engine: another verb
      # is a 404 at the mount, never the engine's route.
      describe "a mount with via:" do
        let(:shop_engine) do
          engine("ShopEngine") do
            get "orders", to: "orders#index"
            post "orders", to: "orders#create"
            match "ping", to: "orders#ping", via: :all
          end
        end

        it "documents only the verbs the mount allows" do
          shop = shop_engine
          app = rails_app { mount shop, at: "/g", via: :get }
          expect(paths_of(app).map { |r| r.values_at(2, 3) }).to eq([%w[get /g/orders], %w[get /g/ping]])
        end

        it "takes a list of verbs" do
          shop = shop_engine
          app = rails_app { mount shop, at: "/g", via: %i[post put] }
          expect(paths_of(app).map { |r| r.values_at(2, 3) }).to eq([%w[post /g/orders], %w[post /g/ping], %w[put /g/ping]])
        end

        it "applies at every level of a nest" do
          shop_engine # defines ShopEngine, which the wrapper mounts
          wrap = engine("WrapEngine") { mount ShopEngine, at: "/s", via: %i[get post] }
          app = rails_app { mount wrap, at: "/w", via: :post }
          expect(paths_of(app).map { |r| r.values_at(2, 3) }).to eq([%w[post /w/s/orders], %w[post /w/s/ping]])
        end

        it "documents every verb of a mount with no via:" do
          shop = shop_engine
          app = rails_app { mount shop, at: "/g" }
          expect(paths_of(app).map(&:last).tally).to eq("/g/orders" => 2, "/g/ping" => 5)
        end
      end

      it "skips a Rack mount that is not an engine" do
        app = rails_app do
          mount ->(_env) { [200, {}, []] } => "/sidekiq"
          get "x", to: "x#index"
        end
        expect(paths_of(app).map(&:last)).to eq(["/x"])
      end

      it "restores the single route set with engines: false" do
        billing = engine("BillingEngine") { post "refunds", to: "refunds#create" }
        app = rails_app do
          get "x", to: "x#index"
          mount billing => "/billing"
        end
        expect(paths_of(app, engines: false).map(&:last)).to eq(["/x"])
      end

      it "places the engine's operations under paths in the export" do
        billing = engine("BillingEngine") { post "refunds", to: "refunds#create" }
        klass = controller_class(path: "refunds") { permit_params(:create) { required :amount, :integer } }
        app = rails_app { mount billing => "/billing" }
        doc = described_class.document(controllers: [klass], routes: described_class.rails_routes(app))
        expect(doc["paths"].keys).to eq(["/billing/refunds"])
        expect(doc).not_to have_key("x-permittable-controllers")
      end
    end
  end

  describe "the documented error shape" do
    # ERROR_SCHEMA is the one part of the export that is hand-written rather
    # than derived from a contract, so it is the one part that can drift from
    # what the server actually renders. Render a real violation and hold the
    # schema to it.
    def rendered_envelope(&declaration)
      klass = controller_class(&declaration)
      c = klass.new(params: {})
      c.define_singleton_method(:action_name) { "create" }
      begin
        c.permitted_params
      rescue Permittable::InvalidParameters => e
        c.render_invalid_parameters(e)
      end
      c.rendered[:json]
    end

    it "describes every key the envelope actually carries" do
      body = rendered_envelope { permit_params(:create) { required :email, :string, message: "must be an email" } }
      error_schema = described_class::ERROR_SCHEMA

      expect(body.keys.map(&:to_s)).to match_array(error_schema["properties"].keys)
      expect(body[:error].keys.map(&:to_s))
        .to all(be_in(error_schema["properties"]["error"]["properties"].keys))

      detail_schema = error_schema["properties"]["error"]["properties"]["details"]["items"]
      body[:error][:details].each do |entry|
        expect(entry.keys.map(&:to_s)).to all(be_in(detail_schema["properties"].keys))
        expect(detail_schema["required"]).to all(be_in(entry.keys.map(&:to_s)))
      end
    end

    it "lists every violation code the gem can emit" do
      description = described_class::ERROR_SCHEMA
                    .dig("properties", "error", "properties", "details", "items", "properties", "code", "description")
      %w[missing invalid_type inclusion format length depth unknown invalid].each do |code|
        expect(description).to include(code)
      end
    end

    # ERROR_SCHEMA/PROBLEM_SCHEMA are frozen, but only shallowly (Ruby's
    # #freeze never recurses), so a caller mutating a nested level of a
    # document's components — an easy mistake, since the rest of the
    # document is caller-owned data — was silently corrupting the shared
    # constant itself, for every document generated for the rest of the
    # process.
    it "hands out an independent copy of the error schema, not the frozen constant by reference" do
      klass = controller_class { permit_params(:create) { required :name, :string } }
      doc = described_class.document(controllers: [klass])
      message_schema = doc["components"]["schemas"]["PermittableInvalidParameters"]["properties"]["error"]["properties"]["message"]

      expect { message_schema["description"] = "MUTATED" }.not_to raise_error

      fresh = described_class.document(controllers: [klass])
      fresh_message_schema = fresh["components"]["schemas"]["PermittableInvalidParameters"]["properties"]["error"]["properties"]["message"]
      expect(fresh_message_schema).not_to have_key("description")
      expect(described_class::ERROR_SCHEMA["properties"]["error"]["properties"]["message"]).not_to have_key("description")
    end
  end

  describe "the golden document" do
    # The full pipeline over the README's kitchen-sink contract, compared
    # byte-for-byte against a committed fixture — this is the determinism
    # guarantee that makes generated documents committable and diff-stable.
    def golden_document
      klass = controller_class do
        permit_params :create, :update, root: :user, unknown: :error, desc: "Create or update a user" do
          required :name,  :string,  length: 1..80, desc: "Display name"
          required :email, :string,  format: /\A[^@\s]+@[^@\s]+\z/, example: "jo@example.com"
          optional :age,   :integer, in: 18..120
          optional :ssn,   :string,  sensitive: true
          optional :plan,  :string,  in: %w[free pro], default: "free"
          array    :tag_names, of: :string, length: 0..10
          optional :address do
            required :city, :string
            optional :zip,  :string, format: /\A\d{5}\z/
          end
        end
      end
      described_class.document(
        controllers: [klass],
        info: { "title" => "Golden API", "version" => "1.0.0" },
        routes: [{ controller: "users", action: "create", verb: "POST", path: "/users" },
                 { controller: "users", action: "update", verb: "PATCH", path: "/users/{id}" },
                 { controller: "users", action: "update", verb: "PUT", path: "/users/{id}" }]
      )
    end

    it "matches the committed fixture exactly" do
      fixture = File.expand_path("fixtures/openapi.json", __dir__)
      expect("#{JSON.pretty_generate(golden_document)}\n").to eq(File.read(fixture))
    end

    # OpenAPI requires operationId to be unique across the document; a
    # duplicate makes it invalid and makes client generators emit two
    # methods with one name. Asserted over the generated document, not the
    # fixture, so it holds the exporter to account rather than a file. The
    # wider collision shapes are covered under .document.
    it "never repeats an operationId" do
      doc = golden_document
      verbs = doc["paths"].values.flat_map(&:keys)
      expect(verbs).to include("patch", "put"), "golden document no longer exercises a PATCH|PUT pair"

      expect(operation_ids(doc).tally.select { |_, count| count > 1 }).to be_empty
    end

    # OpenAPI 3.1 requires a path-template variable to be declared as a path
    # parameter; a document that templates {id} without declaring it is
    # invalid, and every member route produced one. Asserted as an invariant
    # over the whole document rather than per-operation, so it also covers
    # operations added later.
    it "declares every variable it templates, everywhere" do
      fixture = JSON.parse(File.read(File.expand_path("fixtures/openapi.json", __dir__)))
      templated = fixture["paths"].keys.grep(/\{/)
      expect(templated).not_to be_empty, "fixture no longer exercises a templated path"

      fixture["paths"].each do |path, operations|
        variables = path.scan(/\{(\w+)\}/).flatten
        operations.each_value do |operation|
          declared = operation.fetch("parameters", []).select { |p| p["in"] == "path" }
          expect(declared.map { |p| p["name"] }).to match_array(variables), "#{path} declares #{declared.inspect}"
          expect(declared).to all(include("required" => true))
        end
      end
    end
  end
end
