require "erb"
require "permittable/version"
require "permittable/json_schema"

module Permittable
  # Assembles OpenAPI 3.1 fragments and documents from Permittable contracts.
  # Plain Ruby over the frozen contract registry — Rails is not required; the
  # `permittable:openapi` rake task (loaded by the Railtie) supplies the
  # Rails-only parts: eager loading, controller discovery, and the route
  # descriptors that turn operations into real `paths` entries.
  #
  # Everything the exporter cannot know is left visible rather than guessed:
  # actions covered only by a catch-all rule on a host without
  # `action_methods` appear under the "*" key with `x-permittable-catch-all`,
  # and operations with no matching route — or whose path+verb slot another
  # controller already claimed, which a document cannot represent twice, or
  # whose route an earlier route of the same URL shape shadows — land in
  # `x-permittable-controllers` instead of being dropped silently.
  module OpenAPI
    module_function

    # One violation, in whichever shape the app renders — the same
    # { param:, code: } entry rides in the envelope's `details` and the
    # problem document's `errors`.
    VIOLATION_SCHEMA = {
      "type" => "object",
      "properties" => {
        "param" => {
          "type" => "string",
          "description" => "Fully-qualified parameter path, e.g. user.address.zip or line_items[1].sku"
        },
        "code" => {
          "type" => "string",
          "description" => "missing / invalid_type / inclusion / format / length / depth / unknown / " \
                           "invalid, or a contract-specific symbol"
        },
        # Present only when the field declares `message:` or the app has
        # I18n copy for the code; a violation without one keeps the bare
        # { param:, code: } shape, so this is not required.
        "message" => {
          "type" => "string",
          "description" => "Human-readable copy for this violation, when the contract or I18n supplies it"
        }
      },
      "required" => %w[param code]
    }.freeze

    # The error envelope rendered by render_invalid_parameters (see
    # ErrorEnvelope): code/details are present on every violation this gem
    # raises, message always.
    ERROR_SCHEMA = {
      "type" => "object",
      "properties" => {
        "success" => { "type" => "boolean", "enum" => [false] },
        "error" => {
          "type" => "object",
          "properties" => {
            "message" => { "type" => "string" },
            "code" => { "type" => "string", "enum" => ["invalid_parameters"] },
            "details" => { "type" => "array", "items" => VIOLATION_SCHEMA }
          },
          "required" => %w[message]
        }
      },
      "required" => %w[success error]
    }.freeze

    # RFC 9457 Problem Details, the shape rendered when
    # `Permittable.error_format = :problem`. `type` and `instance` are
    # URI-references; `errors` is the field-violation extension member.
    PROBLEM_SCHEMA = {
      "type" => "object",
      "properties" => {
        "type" => {
          "type" => "string", "format" => "uri-reference",
          "description" => "Problem type URI — \"about:blank\" unless the app sets Permittable.problem_base_uri"
        },
        "title" => { "type" => "string", "enum" => ["Invalid parameters", "Malformed request"] },
        "status" => { "type" => "integer", "enum" => [400, 422] },
        "detail" => { "type" => "string" },
        "instance" => { "type" => "string", "format" => "uri-reference" },
        "errors" => { "type" => "array", "items" => VIOLATION_SCHEMA }
      },
      "required" => %w[title status]
    }.freeze

    # Instance methods the concern itself adds to every including controller.
    # Permittable::ActionMethods already keeps them out of action_methods; this
    # is a defensive filter so they are never documented as endpoints. Resolved
    # lazily — at file-load time the concern's module body may not have run.
    def concern_methods
      @concern_methods ||= Permittable.public_instance_methods(false).map(&:to_s).freeze
    end

    # Gems whose public methods are the framework's own: the ones a controller
    # gets from the modules Rails mixes in (Rendering, Head, Callbacks, ViewPaths,
    # Rescuable, ...) and from the class attributes those define on it.
    FRAMEWORK_GEMS = %w[actionpack actionview activesupport activemodel railties].freeze

    # Rails reads a controller's internal methods off its nearest abstract
    # class: ActionController::Base includes all of those modules, so they are
    # internal on a Base or API controller, but ActionController::Metal includes
    # none, so on one built directly on it every public method of an included
    # module is an action_methods entry. A method is the framework's when it
    # is defined in one of its gems, by whichever module or class_attribute
    # put it on the controller; a method the app defines, in the class or in a
    # concern of its own, stays an action. So does one a superclass declares in
    # its own file, even a framework controller's (Rails::HealthController#show):
    # a method defined elsewhere in a gem, such as the class_attribute readers
    # an app's parent class gets from the modules it includes, is not one.
    def framework_method?(controller, action)
      return false unless controller.respond_to?(:instance_method)

      method = controller.instance_method(action)
      file = method.source_location&.first
      return false if file.nil? || framework_roots.none? { |root| file.start_with?(root) }

      !declared_by_superclass?(method, controller, file)
    rescue NameError
      false
    end

    # Whether `method` is written in the file that defines its owner, a class
    # other than the controller itself. An anonymous owner has no such file.
    def declared_by_superclass?(method, controller, file)
      owner = method.owner
      owner.is_a?(Class) && owner != controller && !owner.name.nil? &&
        Object.const_source_location(owner.name)&.first == file
    end

    # Resolved lazily, like concern_methods: the gems load after this file.
    # Real paths, which is what source_location reports: a gem's own path is
    # only expanded, so one reached through a symlink would never match.
    def framework_roots
      @framework_roots ||= FRAMEWORK_GEMS.filter_map do |name|
        path = Gem.loaded_specs[name]&.full_gem_path or next
        File.join(File.realpath(path), "")
      rescue SystemCallError
        File.join(path, "")
      end.freeze
    end

    # Shared `components` for any document referencing Permittable responses.
    #
    # Unlike a rule's monitor mode — which the exporter reads only from the
    # contract, never from runtime configuration — the error FORMAT has no
    # per-contract declaration to read: it is one app-wide setting, and an
    # export runs inside the app that made it. Reading it is what keeps the
    # documented response shape from drifting from the rendered one.
    def components
      {
        "schemas" => { "PermittableInvalidParameters" => error_schema },
        "responses" => {
          "PermittableBadRequest" => error_response(
            "The root: key is missing or not an object — the request envelope itself is malformed."
          ),
          "PermittableUnprocessableEntity" => error_response(
            "One or more parameters violated the action's contract; details names each offender."
          )
        }
      }
    end

    def problem_format?
      Permittable.error_format == :problem
    end

    # ERROR_SCHEMA/PROBLEM_SCHEMA are frozen, but `.freeze` is shallow — only
    # the top-level Hash is frozen, not the Hashes nested inside it — so
    # handing either constant out by reference let a caller mutate a nested
    # level of ITS document and permanently corrupt the shared constant for
    # every document generated for the rest of the process. `deep_dup` (the
    # same ActiveSupport helper the contract registry uses to copy authored
    # default:/example: values before freezing, see permittable.rb) gives
    # every caller its own independent copy instead.
    def error_schema
      (problem_format? ? PROBLEM_SCHEMA : ERROR_SCHEMA).deep_dup
    end

    def error_media_type
      problem_format? ? ErrorEnvelope::PROBLEM_MEDIA_TYPE : "application/json"
    end

    def error_response(description)
      {
        "description" => description,
        "content" => {
          error_media_type => {
            "schema" => { "$ref" => "#/components/schemas/PermittableInvalidParameters" }
          }
        }
      }
    end

    # OpenAPI requestBody object for the contract covering `action`, nil when
    # no contract does. `required` mirrors the runtime: a rooted contract
    # rejects a bodyless request outright (400), and so does any top-level
    # required field (missing).
    def request_body_for(controller, action)
      rule = controller.permit_rule_for(action)
      rule && rule_request_body(rule, controller)
    end

    def rule_request_body(rule, controller)
      media_type = body_media_type(rule)
      schema = JsonSchema.rule(rule)
      exempt = exempt_keys(controller)
      schema = form_schema(schema, rule, exempt) if media_type == "multipart/form-data"
      allow_form_keys!(schema, exempt) if media_type != "multipart/form-data" && rule[:unknown] == :error && !rule[:root]
      {
        "required" => !!(rule[:root] || rule[:fields].any? { |f| f[:required] }),
        "content" => { media_type => { "schema" => schema } }
      }
    end

    # The top-level keys the runtime exempts under `unknown: :error`: the
    # constant list it subtracts (UNCHECKED_TOP_LEVEL_KEYS) plus the CSRF
    # parameter the controller renamed, which it reads off the controller too
    # (permittable_configured_csrf_key). Per-instance overrides and an image
    # submit's x/y pair cannot be known here.
    def exempt_keys(controller)
      token = controller.request_forgery_protection_token if controller.respond_to?(:request_forgery_protection_token)
      (Permittable::UNCHECKED_TOP_LEVEL_KEYS + [token&.to_s]).compact.uniq
    end

    # Under `unknown: :error` the runtime still exempts Rails' routing and form
    # keys (`exempt`, see exempt_keys) at the top of a rootless contract, so a
    # JSON body carrying `authenticity_token`, `format` or `_method` (a form's
    # fields sent as JSON, a record echoed back) is accepted, and the body
    # schema must not forbid it. They
    # stay in as free, never-required properties, as the multipart body lists
    # them (see form_schema). A name the contract declares keeps its own
    # schema. A `root:` rule needs none of this: the keys sit outside the root,
    # in a wrapper that is permissive already. The plain JsonSchema.rule and
    # Contract#json_schema describe the contract, not an HTTP body, and a
    # standalone Contract exempts no form key, so they do not list them.
    def allow_form_keys!(schema, exempt)
      exempt.each { |key| schema["properties"][key] ||= {} }
    end

    # A multipart body is not one JSON object: each part is a form field, and
    # Rails reads the part NAMES. `user[avatar]` is the avatar of the `user`
    # hash and a repeated `docs[]` is an array, so the schema's properties
    # carry those names, flat, instead of nesting `user` as a single part
    # (which a client would send as one JSON part, unable to hold the file).
    # An array of hashes is sent in the indexed form Rails' fields_for renders
    # (`items[0][photo]`, `items[1][photo]`, which the runtime reads), so its
    # leaves are `patternProperties` with an anchored pattern each. What a
    # flat body cannot say, a container's own `required`, bounds, `nullable`,
    # `desc:` and `validate:` marker, rides in `x-permittable-form-groups`,
    # keyed by the container's bracket name.
    #
    # Under `unknown: :error` the flat body refuses every other name, which
    # covers each nesting level at once (`user[address][bogus]` is no listed
    # name). It must then also list what the server still accepts: a
    # nullable container's null (`user[docs]=""`), the keys of a :json
    # field (`user[extra][any]`), and, for a `root:` rule, any part outside
    # the root, which the runtime never reads; a rootless rule instead gets
    # the keys (`exempt`, see exempt_keys) the runtime exempts at the top level.
    def form_schema(json_schema, rule, exempt)
      root = rule[:root] && rule[:root].to_s
      form = { properties: {}, patterns: {}, required: [], groups: {}, clauses: [], dependent: {},
               strict: rule[:unknown] == :error }
      flatten_form(json_schema, [], true, form, skip_group: root)
      if form[:strict] && root
        form[:patterns]["^(?!#{form_escape(root)}(?:\\[|$))"] = {}
      elsif form[:strict]
        form[:patterns]["^(?:#{exempt.map { |key| form_escape(key) }.join('|')})$"] = {}
      end
      schema = { "type" => "object", "properties" => form[:properties] }
      schema["patternProperties"] = form[:patterns] unless form[:patterns].empty?
      schema["additionalProperties"] = false if form[:strict]
      schema["required"] = form[:required] unless form[:required].empty?
      schema["dependentRequired"] = form[:dependent] unless form[:dependent].empty?
      form[:clauses].one? ? schema.merge!(form[:clauses].first) : (schema["allOf"] = form[:clauses] if form[:clauses].any?)
      schema["x-permittable-form-groups"] = form[:groups] unless form[:groups].empty?
      schema["x-permittable-finalize"] = true if rule[:finalize]
      schema
    end

    GROUP_KEYS = %w[minItems maxItems description x-permittable-custom-validation].freeze

    # `path` is the part name as segments: a key, or :index for the number
    # an array of hashes' element carries. A path with no :index is a plain
    # property name; one with an :index becomes a pattern. `required` is
    # relative to the element inside an array of hashes: patterns cannot
    # carry it, but a group inside the element (`items[][info]`) can.
    def flatten_form(schema, path, required, form, skip_group: nil)
      if form_container?(schema, "object")
        form_group!(schema, path, required, form, skip_group)
        # A nullable container may be sent as null, which sends none of its parts.
        present = required && !Array(schema["type"]).include?("null")
        form_clauses!(schema, path, present, form)
        form_null_clause!(schema, path, form, skip_group) if required && !present
        schema["properties"].each do |key, child|
          flatten_form(child, path + [key], present && schema.fetch("required", []).include?(key), form,
                       skip_group: skip_group)
        end
      elsif form_container?(schema, "array") && form_container?(schema["items"], "object")
        form_group!(schema, path, required, form, skip_group)
        flatten_form(schema["items"], path + [:index], true, form, skip_group: skip_group)
      else
        if Array(schema["type"]).include?("array")
          schema, required = form_list(schema, path, required, form)
          path += [""]
        end
        form[:patterns]["#{form_pattern(path).delete_suffix('$')}\\["] = {} if form[:strict] && form_opaque?(schema)
        form_leaf!(schema, path, required, form)
      end
    end

    # A required nullable container is met by its null part (`a=""`) or by the
    # parts it requires when it is not null; flat `required` can say neither,
    # so an anyOf does. A nullable container nested in it may be null too, so
    # its parts are not among those required, and it gets no clause of its own
    # (that would need an `if`); the same goes for one inside an array's element.
    def form_null_clause!(schema, path, form, skip_group)
      return if path.empty? || path.include?(:index)

      inner = form.merge(properties: {}, patterns: {}, required: [], groups: {}, clauses: [], dependent: {})
      flatten_form(schema.merge("type" => "object"), path, true, inner, skip_group: skip_group)
      return if inner[:required].empty?

      form[:clauses] << { "anyOf" => [{ "required" => [form_name(path)] }, { "required" => inner[:required] }] }
    end

    # The date_select clauses (see JsonSchema.date_parts_clauses!) of a
    # container that is always there, under the flat part names. Inside an
    # array's element or behind an optional or nullable container they
    # would need a condition a flat body cannot state, so they stay off.
    def form_clauses!(schema, path, present, form)
      return unless present && !path.include?(:index)

      renamed = form_rename(schema.slice("anyOf", "allOf", "not", "dependentRequired"), path)
      form[:dependent].merge!(renamed.delete("dependentRequired") || {})
      form[:clauses].concat(renamed["allOf"] || renamed.map { |key, clause| { key => clause } })
    end

    def form_rename(node, path)
      case node
      when Array then node.map { |item| form_rename(item, path) }
      when Hash
        node.to_h do |key, value|
          renamed = case key
                    when "dependentRequired"
                      value.to_h { |k, v| [form_name(path + [k]), v.map { |n| form_name(path + [n]) }] }
                    when "required" then value.map { |n| form_name(path + [n]) }
                    else form_rename(value, path)
                    end
          [key, renamed]
        end
      else node
      end
    end

    def form_opaque?(schema)
      Array(schema["type"]).include?("object") && !schema.key?("properties")
    end

    # The part a nullable container's null is sent as: an empty string.
    def form_null!(path, form)
      form_leaf!({ "const" => "" }, path, false, form) if form[:strict]
    end

    # A nullable array's null is an empty part named without the `[]`
    # (`docs=""`); `docs[]=""` is an empty array. So the `docs[]` leaf loses
    # "null" and the group entry, under the name the null is sent as, says so,
    # and carries `required` too: listing `docs[]` as required would refuse
    # the null, which sends no `docs[]` part. Returns [leaf schema, required].
    def form_list(schema, path, required, form)
      types = Array(schema["type"])
      return [schema, required] unless types.include?("null")

      form[:groups][form_name(path.map { |k| k == :index ? "" : k })] = { "required" => required, "nullable" => true }
      form_null!(path, form)
      types -= ["null"]
      [schema.merge("type" => types.one? ? types.first : types), false]
    end

    def form_leaf!(schema, path, required, form)
      if path.include?(:index)
        form[:patterns][form_pattern(path)] = schema
      else
        name = form_name(path)
        form[:properties][name] = schema
        form[:required] << name if required
      end
    end

    def form_name(path)
      path.each_with_index.map { |key, i| i.zero? ? key.to_s : "[#{key}]" }.join
    end

    def form_pattern(path)
      body = path.each_with_index.map do |key, i|
        text = key == :index ? '-?\\d+' : form_escape(key)
        i.zero? ? text : "\\[#{text}\\]"
      end
      "^#{body.join}$"
    end

    def form_escape(key)
      key.to_s.gsub(JsonSchema::EcmaPattern::SYNTAX_ESCAPE) { |c| "\\#{c}" }
    end

    def form_group!(schema, path, required, form, skip_group)
      return if path.empty? || path == [skip_group] || path.last == :index

      group = { "required" => required }
      if Array(schema["type"]).include?("null")
        group["nullable"] = true
        form_null!(path, form)
      end
      GROUP_KEYS.each { |key| group[key] = schema[key] if schema.key?(key) }
      form[:groups][form_name(path.map { |k| k == :index ? "" : k })] = group
    end

    def form_container?(schema, kind)
      return false unless schema.is_a?(Hash) && Array(schema["type"]).include?(kind)

      kind == "array" ? schema.key?("items") : schema["properties"].is_a?(Hash)
    end

    # An upload cannot travel in JSON, so a rule with a :file field anywhere
    # in it describes a multipart/form-data body; every other rule stays
    # application/json.
    def body_media_type(rule)
      rule[:fields].any? { |f| file_field?(f) } ? "multipart/form-data" : "application/json"
    end

    def file_field?(field)
      field[:type] == :file || field[:of] == :file || (field[:fields] || []).any? { |f| file_field?(f) }
    end

    # { action => operation } for every action the controller's contracts
    # cover, resolved through permit_rule_for so last-matching-rule-wins holds
    # in the documentation exactly as it does at request time.
    def operations_for(controller)
      documented_actions(controller).to_h { |action| [action, operation_for(controller, action)] }
    end

    # Explicitly-declared actions in declaration order; when a catch-all rule
    # exists, the controller's remaining action_methods (sorted) follow — or
    # the literal "*" on hosts without action_methods (plain-Ruby params
    # ducks), where the covered action set is unknowable.
    def documented_actions(controller)
      contracts = controller.permittable_contracts
      explicit = contracts.flat_map { |rule| rule[:actions] }.uniq
      return explicit unless contracts.any? { |rule| rule[:actions].empty? }
      return explicit + ["*"] unless controller.respond_to?(:action_methods)

      actions = controller.action_methods.map(&:to_s).sort - explicit - concern_methods
      explicit + actions.reject { |action| framework_method?(controller, action) }
    end

    def operation_for(controller, action)
      # "*" is the catch-all's marker on a plain host; a rule that names "*"
      # literally is an ordinary action and is found through permit_rule_for.
      rule = (action == "*" && controller.permittable_contracts.reverse_each.find { |r| r[:actions].empty? }) ||
             controller.permit_rule_for(action)
      operation = {}
      key = controller_key(controller)
      operation["operationId"] = "#{key.tr('/', '_')}_#{action}" if key && action != "*"
      # dup: the stored desc is frozen, and a caller editing the generated
      # document in place must neither raise nor reach the contract.
      operation["description"] = rule[:desc].dup if rule[:desc]
      operation["requestBody"] = rule_request_body(rule, controller)
      operation["responses"] = responses_for(rule)
      # The docs must not promise a 422 the server doesn't yet send. Only
      # the rule's own declaration is contract data — the app-wide
      # Permittable.mode is runtime configuration the export can't see.
      operation["x-permittable-mode"] = "monitor" if rule[:mode] == :monitor
      operation["x-permittable-catch-all"] = true if action == "*" && rule[:actions].empty?
      # `finalize` is flagged on the rule's object schema too (see
      # JsonSchema.rule), but that sits inside the requestBody, and an
      # operation can end up with no body (every field a path variable) while
      # finalize still refuses requests. The operation is the one object that
      # is always there, so the marker rides on it as well.
      operation["x-permittable-finalize"] = true if rule[:finalize]
      operation
    end

    def responses_for(rule)
      responses = {}
      responses["400"] = { "$ref" => "#/components/responses/PermittableBadRequest" } if rule[:root]
      responses["422"] = { "$ref" => "#/components/responses/PermittableUnprocessableEntity" }
      responses
    end

    # A complete OpenAPI 3.1 document. `routes:` is an optional array of
    # { controller:, action:, verb:, path: } descriptors (see rails_routes);
    # operations with a matching descriptor become `paths` entries, the rest
    # are grouped by controller under `x-permittable-controllers`.
    def document(controllers:, info: {}, routes: nil)
      paths = {}
      unrouted = {}
      slots = []
      # An unaudited route (see route_target) names no operation.
      routes, shadows = collapse_shapes(routes&.reject { |route| route[:unaudited] })
      targets = route_targets(routes, controllers)
      routing = RouteIndex.new(targets, targets.keys.filter_map { |owner, _| owner if owner.is_a?(Class) }.to_set)
      # A class listed twice would find every slot its first pass claimed and
      # land under x-permittable-controllers, colliding with itself there.
      controllers.uniq(&:object_id).each do |controller|
        operations = operations_for(controller)
        next if operations.empty?

        slots.concat(place_operations(controller, operations, routing, paths, unrouted))
      end
      note_shadows(paths, shadows)
      assign_unique_operation_ids(slots)
      doc = {
        "openapi" => "3.1.0",
        "info" => { "title" => "Permittable contracts", "version" => VERSION }.merge(info),
        "paths" => paths,
        "components" => components
      }
      doc["x-permittable-controllers"] = unrouted unless unrouted.empty?
      doc
    end

    # Where one operation sits in the document: a path+verb slot under
    # `paths`, or an action under x-permittable-controllers (verb and path
    # nil). `holder[field]` is the placed operation; `id` its natural
    # operationId; `owner` the [controller key, action] it documents.
    OperationSlot = Struct.new(:holder, :field, :verb, :id, :owner, :path)

    # `targets` is route_targets' result; `claimed` the listed classes some
    # route's key names, which are matched by that and never by controller_path.
    RouteIndex = Struct.new(:targets, :claimed)

    # { [controller, action] => [[path, verb, template], ...] }, in route
    # order. Built once, with each verb normalised once: matching every
    # operation against every route made placement quadratic in the size of
    # the route set. A route declared twice names one slot, so it is kept
    # once — not counted as an operation colliding with itself. `template`
    # is the route's own spelling when collapse_shapes placed it under
    # another route's, nil otherwise.
    #
    # Only OpenAPI's own verbs name a slot. Rails routes any verb in
    # ActionDispatch::Request::HTTP_METHODS — `via: :report`, `:mkcalendar`,
    # `:search` and the rest of WebDAV and CalDAV — but a Path Item has fields
    # for eight, and any other key makes the whole document invalid. A route
    # on such a verb places nothing; an operation reached by no other route
    # lands under x-permittable-controllers, as an unrouted one does.
    def route_targets(routes, controllers = [])
      return {} if routes.nil?

      resolved = {}
      controllers = controllers.to_set

      routes.select { |route| OPENAPI_VERBS.include?(verb_of(route)) }
            .group_by { |route| [route_owner(route[:controller].to_s, controllers, resolved), route[:action].to_s] }
            .transform_values do |matching|
              matching.group_by { |route| [route[:path], verb_of(route), route[:template]] }.map do |slot, same|
                # Several routes can reach one slot (a constrained one ahead
                # of a plain one): a name leaves the body only if every one
                # of them fills it.
                [*slot, same.map { |route| Array(route[:defaults]) }.reduce(:&)]
              end
            end
    end

    # Rails dispatches a route to the class its `controller:` key names
    # (`admin/posts` is Admin::PostsController), whatever that class's own
    # controller_path says. So a route whose key resolves to one of
    # `controllers` belongs to that class, and any other key stays the string
    # it is, which place_operations matches to a controller_path only for a
    # class no route reaches by its name (a hand-built descriptor, an
    # anonymous class). Two classes sharing a controller_path keep their own
    # routes this way, and a class never claims the route of an unlisted one.
    def route_owner(key, controllers, resolved)
      klass = resolved.fetch(key) { resolved[key] = routed_controller(key) }
      controllers.include?(klass) ? klass : key
    end

    # The fixed fields of an OpenAPI 3.1 Path Item that hold an operation.
    OPENAPI_VERBS = %w[get put post delete options head patch trace].freeze

    # OpenAPI forbids two path templates that differ only in their variable
    # names: `/{locale}` and `/{slug}` are one path to it. rails_routes keeps
    # one route's own variants apart, but two routes can still spell one
    # shape two ways — `scope "(:locale)"` makes it common, its root being
    # `/{locale}` and its `get ":slug"` `/{slug}` — and so can a hand-built
    # list. Routes are read in the order given, which for rails_routes is
    # the order Rails tries them, so the route Rails reaches first wins:
    #
    # - The first spelling of a shape names its path. A later route of the
    #   shape under another verb is placed there too, since Rails picks the
    #   verb before it fills a segment (`POST /foo` reaches `post ":slug"`
    #   whatever GET route comes before it). The shared path names its
    #   variables after the first route, so the later one's own spelling
    #   rides along as `template:` and is published as `x-permittable-path`.
    # - Under a verb an earlier route of the shape already answers, a later
    #   spelling is shadowed: Rails sends the URL to the earlier route, and
    #   reaches the later one only when that route's constraints reject the
    #   request (`scope "(:locale)", locale: /en|fr/` passes `/foo` on to
    #   `:slug`). It is not emitted as a second, forbidden path, nor dropped
    #   without a trace: it is listed under `x-permittable-shadows` on the
    #   slot it shares (note_shadows), and an operation left with no slot
    #   lands in x-permittable-controllers like any whose slot is taken.
    #   Every shadowed route is listed, reachable or not: request
    #   constraints and constraint objects can let a request past the
    #   earlier route, and the descriptors do not carry them.
    #
    # A second route with the SAME spelling is not a shape collision; it is
    # the slot collision place_operations already settles. Returns the
    # routes to place and { [path, verb] => shadowed routes }.
    def collapse_shapes(routes)
      return [routes, {}] if routes.nil?

      spelling = {}
      first_at = {}
      shadows = {}
      kept = routes.filter_map do |route|
        path = route[:path].to_s
        verb = verb_of(route)
        shape = path.gsub(/\{\w+\}/, "{}")
        shared = (spelling[shape] ||= path)
        listed = Array(route[:shadows]).map { |alternate| shadow_entry(route, alternate) }
        if (first_at[[shape, verb]] ||= path) == path
          (shadows[[shared, verb]] ||= []).concat(listed) unless listed.empty?
          shared == path ? route : route.merge(path: shared, template: path)
        else
          (shadows[[shared, verb]] ||= []).push(shadow_entry(route, path), *listed)
          nil
        end
      end
      [kept, shadows]
    end

    def shadow_entry(route, path)
      { "path" => path, "controller" => route[:controller].to_s, "action" => route[:action].to_s }
    end

    # Lists, on the operation at each slot, the same-shaped routes it
    # shadows (collapse_shapes) and, from rails_routes' `shadows:`, the
    # variants of its own route that a constraint keeps reachable. A slot
    # with no documented operation has nowhere to say it; the shadowed
    # operation is not moved in, because the route set still sends that URL
    # to the slot's own, undocumented route.
    def note_shadows(paths, shadows)
      shadows.each do |(path, verb), entries|
        holder = paths[path]
        next unless holder&.key?(verb)

        # The same operation object may sit at other slots, so the note goes
        # on a copy, as an operationId rename does.
        holder[verb] = holder[verb].merge("x-permittable-shadows" => entries.uniq)
      end
    end

    # Places every operation and returns the slots it filled, for
    # assign_unique_operation_ids, which ranks them by what they are: the
    # order they are returned in names nothing.
    def place_operations(controller, operations, routing, paths, unrouted)
      key = controller_key(controller) || controller.inspect
      operations.each_with_object([]) do |(action, operation), slots|
        owner = [key, action]
        # A path+verb pair carries exactly one operation, so a slot another
        # controller already claimed is not written over: the loser stays
        # visible under x-permittable-controllers, where an operation with no
        # route at all lands, rather than disappearing from the document.
        # rails_routes already drops a route that an unconstrained one ahead
        # of it answers (see drop_shadowed), so a claimed slot comes from a
        # route behind a constrained one, from two route lists concatenated,
        # or from hand-built descriptors.
        routed = routing.targets[[controller, action]] ||
                 (routing.claimed.include?(controller) ? nil : routing.targets[owner]) || []
        free = action == "*" ? [] : routed.reject { |path, verb| paths.dig(path, verb) }
        if free.empty?
          holder = (unrouted[key] ||= {})
          slots << OperationSlot.new(holder, action, nil, operation["operationId"], owner) unless holder.key?(action)
          holder[action] = operation
        else
          free.each do |path, verb, template, defaults|
            holder = (paths[path] ||= {})
            placed = with_path_parameters(operation, path, controller.permit_rule_for(action), controller,
                                          [template || path, defaults, verb])
            holder[verb] = template ? placed.merge("x-permittable-path" => template) : placed
            slots << OperationSlot.new(holder, verb, verb, operation["operationId"], owner, path)
          end
        end
      end
    end

    # OpenAPI requires operationId to be unique across the document, and
    # client generators name a method after it — a duplicate is an invalid
    # document and, in practice, two methods with one name. One operation is
    # placed at every slot its routes reach: the separate PATCH and PUT
    # routes `resources` draws to update, or one `via: [:patch, :put]` route;
    # with the optional-segment expansion, one route's several paths; with
    # `via: :all` routes, which are documented under each verb, five verbs.
    # And `key.tr("/", "_")` folds admin/users and admin_users into one id.
    #
    # Renaming the scheme would rename every generated client method, so an
    # id that is already unique never changes. Every slot's natural id is
    # known before any is renamed and all of them are reserved, so a suffix
    # can never take a name that is another operation's own id — that
    # operation would otherwise be renamed for a collision it never had.
    # Within a colliding group the slot collision_order ranks first keeps the
    # plain id. Another takes its verb (users_update_put) when that verb
    # differs from the plain id's and the suffixed id is free; otherwise it
    # is numbered in rank order (posts_create_2 for a second POST,
    # users_update_2 for a second PATCH). The suffix names how the slot
    # differs from the plain one, so a verb the two share would say nothing
    # true.
    #
    # The rank is read off each slot's operation, path and verb, never off
    # the order the slots were found in, and groups are visited in id order
    # (so even a suffix two groups could both spell goes the same way every
    # time). Reordering routes.rb or loading a controller earlier therefore
    # renames nothing. What no scheme can avoid is a NEW collider: it takes a
    # suffix or, ranking ahead, takes the plain id from the slot that held
    # it, and every numbered slot ranked behind it moves along one. So
    # adding, removing or renaming a colliding route, action or controller
    # can still rename the other members of its group — never an id that
    # stands alone.
    #
    # Unrouted operations take part: x-permittable-controllers is in the same
    # document and feeds the same generators. They yield the plain id to a
    # routed operation, though, since `paths` is what a client calls.
    def assign_unique_operation_ids(slots)
      slots = slots.select(&:id)
      taken = slots.to_set(&:id)
      next_number = Hash.new(2)
      slots.group_by(&:id).sort_by(&:first).each do |_id, group|
        next if group.one?

        plain, *renamed = collision_order(group)
        renamed.each do |slot|
          by_verb = "#{slot.id}_#{slot.verb}"
          by_verb = nil if slot.verb.nil? || slot.verb == plain.verb || taken.include?(by_verb)
          unique = by_verb || numbered_id(slot.id, taken, next_number)
          taken << unique
          # The same operation object may sit at other slots under its own
          # id, so the rename goes on a copy; merge keeps the key order.
          slot.holder[slot.field] = slot.holder[slot.field].merge("operationId" => unique)
        end
      end
    end

    # The rank within one colliding group. Routed before unrouted. Then by
    # operation, its controller path and then its action compared as
    # strings, so one operation's slots stay together and admin/users#index
    # ranks ahead of admin_users#index whichever controller loaded first; a
    # PATCH in one operation does not take the plain id from a PUT in
    # another. Within one operation, the shallowest path first (fewest
    # segments, then the path as a string), so `/posts` ranks ahead of
    # `/{locale}/posts` and `/users/{id}` ahead of
    # `/orgs/{org_id}/users/{id}`. Then the verb, in VERB_RANK order, which
    # puts PATCH ahead of PUT: `match via: [:put, :patch]` lists PUT first
    # where `resources` lists PATCH first, and without it one pair of routes
    # would name the PATCH method two ways.
    #
    # Every key is a property of the slot itself, and no two slots share all
    # of them (an operation fills a path+verb slot once, and has at most one
    # unrouted entry), so the rank never falls back on the order the slots
    # arrived in. That order (controller load order, then route order) is
    # what used to decide, and why reordering routes.rb could rename a
    # generated client method.
    def collision_order(group)
      group.sort_by do |slot|
        path = slot.path.to_s
        [slot.verb ? 0 : 1, slot.owner, path.count("/"), path, verb_rank(slot.verb)]
      end
    end

    # The order rails_routes expands `via: :all` into, with PATCH moved ahead
    # of PUT (see collision_order). A verb a hand-built descriptor names
    # beyond these ranks after them, alphabetically.
    VERB_RANK = %w[get post patch put delete].freeze

    def verb_rank(verb)
      [VERB_RANK.index(verb) || VERB_RANK.length, verb.to_s]
    end

    # The next free "#{id}_n", n from 2. The counter per id means no number
    # is tried twice for one id, which keeps the pass linear.
    def numbered_id(id, taken, next_number)
      number = next_number[id]
      number += 1 while taken.include?("#{id}_#{number}")
      next_number[id] = number + 1
      "#{id}_#{number}"
    end

    def verb_of(route)
      route[:verb].to_s.downcase
    end

    # OpenAPI 3.1 requires every variable in a path template to be declared as
    # a path parameter — a document templating {id} without declaring it is
    # invalid, which every member route produced. The route set does not say
    # what an :id is, so a variable is a string unless the contract says
    # otherwise: a rootless contract field named like one is that parameter's
    # schema (path_fields), and leaves the body schema.
    #
    # `route` is `[own, defaults, verb]`; `controller` supplies the keys the body
    # exempts (see exempt_keys).
    #
    # `own` is the route's own spelling of the template, which differs
    # from `path` when collapse_shapes placed the route under another
    # route's spelling: the same shape, so the names pair up by position.
    #
    # `defaults` names what the route fills from its `defaults:` (see
    # route_defaults). The router merges those over the body like a
    # templated name, so they leave the body the same way, but the URL does
    # not carry them and they are no path parameter. A name the path
    # templates is that parameter instead: `get "o(/:id)", defaults:
    # { id: 5 }` is a parameter on `/o/{id}` and a default only on `/o`.
    #
    # `verb` is the slot's: under one that carries no body (BODYLESS_VERBS)
    # the fields that stay become query parameters, see query_parameters.
    def with_path_parameters(operation, path, rule, controller, route)
      own, defaults, verb = route
      # A name the path templates twice (a mount and an engine route both
      # name `:id`) is declared once: OpenAPI forbids two parameters with
      # one name and location.
      variables = path.scan(/\{(\w+)\}/).flatten.uniq
      own_names = own.scan(/\{(\w+)\}/).flatten
      supplied = Array(defaults) - own_names
      fields = path_fields(rule, path.scan(/\{(\w+)\}/).flatten.zip(own_names).uniq(&:first))
      parameters = variables.map do |name|
        schema = fields[name] ? path_schema(fields[name]) : { "type" => "string" }
        { "name" => name, "in" => "path", "required" => true, "schema" => schema }
      end
      moved = fields.values + default_fields(rule, supplied)
      bodyless = BODYLESS_VERBS.include?(verb)
      query = query_parameters(rule, moved) if bodyless
      return operation if parameters.empty? && supplied.empty? && !bodyless

      # Inserted ahead of requestBody, where a reader of the document expects
      # it; emission stays deterministic either way.
      operation.each_with_object({}) do |(key, value), out|
        if key == "requestBody"
          parameters += query if query
          out["parameters"] = parameters unless parameters.empty?
          value = query ? nil : body_without(rule, controller, moved, own_names + supplied)
          out["x-permittable-query-unrepresentable"] = true if bodyless && query.nil? && !value.nil?
        end
        out[key] = value unless value.nil?
      end
    end

    # The verbs whose request carries no body in practice. A contract under
    # one is read from the query string, so its fields are documented there.
    BODYLESS_VERBS = %w[get head delete].freeze

    # The query parameters for `rule`'s fields that no path parameter or
    # route default took; [] when none are left, nil when a field cannot be
    # one and the operation keeps its JSON body (flagged
    # x-permittable-query-unrepresentable, see with_path_parameters).
    #
    # A scalar is `name=value`. An array of scalars is Rails' `name[]=a&name[]=b`
    # (style form, explode true, OpenAPI's default for a query parameter), so
    # the parameter is named `name[]`. A flat rooted contract is one
    # deepObject parameter, `root[field]=value`. What a query string has no
    # faithful spelling for stays a body: nested blocks, arrays of hashes,
    # :json and :file fields, and a rooted contract with any of them.
    # A date_select's `field(1i)` parts are not listed here.
    def query_parameters(rule, moved)
      fields = rule[:fields] - moved
      return unless fields.all? { |field| query_field?(field) }
      return if rule[:root] && fields.any? { |field| field[:kind] != :scalar }

      if rule[:root]
        schema = JsonSchema.rule(rule)["properties"][rule[:root].to_s]
        # deepObject serialises {} to nothing, which the server answers with 400 (missing).
        schema = schema.merge("minProperties" => 1) unless schema.key?("required")
        return [{ "name" => rule[:root].to_s, "in" => "query", "required" => true, "style" => "deepObject",
                  "explode" => true, "schema" => schema }]
      end

      fields.map do |field|
        name = field[:kind] == :array ? "#{field[:name]}[]" : field[:name].to_s
        # A date_select's parts meet a required :date or :datetime, so the
        # parameter named for the key alone is never required.
        required = field[:required] && !Permittable::DATE_PARTS.key?(field[:type])
        schema = JsonSchema.field(field)
        # A form/explode client sends nothing for [], which the server answers with 422 (missing).
        if required && field[:kind] == :array && schema["maxItems"] != 0
          schema = schema.merge("minItems" => [schema["minItems"] || 0, 1].max)
        end
        { "name" => name, "in" => "query", "required" => !!required, "schema" => schema }
      end
    end

    def query_field?(field)
      return field[:type] != :file if field[:kind] == :scalar

      field[:kind] == :array && field[:fields].nil? && field[:of] != :file
    end

    # { path variable => the contract's field for it }. Rails merges the
    # route's path parameters over the request's, so a field the route fills
    # from the URL is read from the URL, never from the body: `id` in the
    # body is overwritten, and a request that leaves it out is fine. A rooted
    # contract reads its fields from inside the root, which a path parameter
    # never reaches, so only a rootless one has such fields, and only at its
    # top level. `names` pairs each variable of the placed path with the
    # route's own name for it.
    #
    # Only a scalar field moves. A URL segment is one string, so an array or
    # a hash can never be what it carries (`POST /defs/1,2` against
    # `array :id` is a 422). Such a field stays in the body, where a client
    # can at least say what it means.
    def path_fields(rule, names)
      return {} if rule[:root]

      names.filter_map do |variable, own|
        field = rule[:fields].find { |f| f[:name].to_s == own }
        [variable, field] if field && field[:kind] == :scalar
      end.to_h
    end

    # The rootless contract's fields for the names the route's `defaults:`
    # fill. Unlike a path parameter's, any kind of field goes: the router
    # overwrites the body's value whatever its shape, and no parameter has to
    # carry it.
    def default_fields(rule, names)
      return [] if rule[:root]

      rule[:fields].select { |f| names.include?(f[:name].to_s) }
    end

    # A moved field's schema as the path parameter documents it. The URL
    # always supplies the segment, so a `default:` never applies and the
    # value is never null: `nullable:` would only add "null" to the type.
    def path_schema(field)
      JsonSchema.field(field.except(:default, :nullable))
    end

    # The requestBody for `rule` without the fields a path parameter took
    # over; nil, to leave it out, when that was every field. Such a body
    # would be an empty object. An action declared with no fields at all
    # keeps the empty body it always had.
    #
    # `unknown: :error` forbids every key the contract does not declare, but
    # the runtime exempts the route's path parameters from that check and
    # then overwrites them with the URL's values: `PATCH /widgets/7` with
    # {"id":7,"name":"x"} is a 200 whether or not the contract declares `id`.
    # That is the payload a Rails form, or a client sending a record back,
    # produces, so the schema must not forbid it. Each name the route
    # templates therefore stays in the body as an unconstrained property,
    # any value and never required, since the value is read from the URL and
    # nothing in the body can make the request wrong. A name the route's
    # `defaults:` fill is treated the same. A rooted contract
    # needs none of this: its wrapper object is permissive already.
    def body_without(rule, controller, moved, templated)
      rest = rule[:fields] - moved
      return if rest.empty? && !moved.empty?

      body = rule_request_body(moved.empty? ? rule : rule.merge(fields: rest), controller)
      return body unless rule[:unknown] == :error && !rule[:root]

      properties = body["content"].values.first["schema"]["properties"]
      templated.each { |name| properties[name] ||= {} }
      body
    end

    # Drops every descriptor for a verb and concrete path that an earlier,
    # unconstrained route already answers (rails_routes calls it last).
    # Journey sorts the routes matching a request by precedence, their
    # position in the route set, and dispatches to the first. So with
    # `get "hooks", to: "webhooks#index"` drawn ahead of
    # `match "hooks", to: "webhooks#receive", via: :all`, GET /hooks is
    # index's and receive answers only the other four verbs; drawn the other
    # way round, index is never reached at all. Describing the later route
    # anyway put a phantom `GET /hooks receive` row in the audit, and let the
    # export hand that slot to whichever of the two operations it placed
    # first. Both read their routes from rails_routes, so dropping it there
    # keeps them in agreement with each other and with Rails. A route drawn
    # twice folds into one the same way.
    #
    # Only a route that answers EVERY request for its path and verb hides
    # the ones behind it (see unconditional?). A constrained route answers
    # what its constraint lets through and passes the rest on, so with
    # `constraints(AdminConstraint) { post "settings", ... }` ahead of
    # `post "settings", to: "settings#update"`, every non-admin POST reaches
    # settings#update. The audit is a gate, and a hidden route there is a
    # false pass, so the conservative rule errs towards listing: a
    # constrained route is described as before but never drops anything,
    # even when its constraint happens to admit everything. In the export
    # both routes may then claim one slot, and the second takes the existing
    # fallback (see place_operations).
    #
    # Descriptors arrive in route order (then verb, then optional variant),
    # so the first one seen is the first route. Precedence is a property of
    # ONE route table, which is why this runs once inside each rails_routes
    # call and not in the readers: a list concatenated from an app's and an
    # engine's must not let one shadow the other. An engine followed from its
    # mount is part of that one table, expanded where the mount is drawn, so
    # an app route ahead of the mount hides the engine's route for the same
    # slot and an engine route hides a later app one (see rails_routes). An
    # engine route is unconditional only when its mount is as well.
    #
    # Two more limits, both towards listing more. Only identical templates
    # are compared, so templates that differ at all, even only in a
    # variable's name, are both kept. And only controller routes shadow: a
    # redirect or a Rack endpoint is not described at all, so a controller
    # route behind one on the same path is still listed.
    #
    # `unconditional:` is this method's input only; it is stripped from what
    # it returns, so callers see the descriptor shape they always have. (It
    # is not `shadows:`, which names the same-shaped variants a kept path
    # stands in for and does reach the exporter; see optional_variants.)
    def drop_shadowed(descriptors)
      answered = Set.new
      descriptors.each_with_object([]) do |descriptor, kept|
        slot = descriptor.values_at(:verb, :path)
        next if answered.include?(slot)

        answered << slot if descriptor[:unconditional]
        kept << descriptor.except(:unconditional)
      end
    end

    # Rails's own non-greedy requirement on a glob segment (`*rest`), /.+?/
    # on 6.1 and /.+?/m from 7.0. It narrows nothing.
    GLOB_DEFAULTS = [/.+?/, /.+?/m].freeze

    # Whether a route answers its path and verb for every request, so that no
    # later route with the same template can be reached for them. Rails
    # records a constraint in one of three places on the Journey route, the
    # same on 6.1 and 8.1: a segment requirement (`id: /\d+/`, a
    # `scope "(:locale)", locale: /en|fr/`) in `path.requirements`; a request
    # constraint (subdomain, host) in `constraints`; and a constraint object
    # or lambda, inline or from a `constraints(...)` block, as an app wrapped
    # in Mapper::Constraints whose list is not empty. `defaults:` are not
    # constraints and land in none of these. The glob default is not counted
    # either (Journey::Route#requirements drops it the same way). A route
    # that cannot answer these questions, such as a hand-built duck, counts
    # as constrained: unsure, it hides nothing.
    def unconditional?(route)
      return false unless route.respond_to?(:constraints) && route.respond_to?(:app) &&
                          route.path.respond_to?(:requirements)

      wrapped = route.app.respond_to?(:constraints) ? route.app.constraints : []
      route.constraints.empty? && wrapped.empty? &&
        route.path.requirements.each_value.all? { |requirement| GLOB_DEFAULTS.include?(requirement) }
    end

    # What a `via: :all` route answers, in the "|"-joined form Journey uses
    # for a route with several verbs.
    ALL_VERBS = "GET|POST|PUT|PATCH|DELETE".freeze

    # { controller:, action:, verb:, path: } descriptors from a Rails
    # application's route set. Duck-typed against Journey routes (each one
    # responds to requirements / verb / path.spec) so it stays unit-testable
    # without Rails; Rails path params become OpenAPI templates — both the
    # `:id` form and the `*rest` wildcard, which is a real route shape
    # (`get "files/*path"`) and is not a valid OpenAPI template left as-is.
    #
    # An optional group is expanded into the concrete paths it stands for:
    # parentheses are not valid in an OpenAPI path template, so leaving
    # `scope "(:locale)"` as `(/{locale})/posts` made the whole document fail
    # validation. Each variant is its own descriptor, so each path's variables
    # are required there — which, for that path, they are. The variants are
    # worked out once per route, before the verb split: they are the same
    # for every verb the route answers.
    #
    # Each descriptor also carries `route:`, the index of the route it came
    # from, so a reader counting routes rather than paths (Audit.summary) can
    # tell one route's expanded variants from a second route that happens to
    # reach the same action. The exporter ignores it.
    #
    # A variant that stands in for a same-shaped variant a constraint keeps
    # reachable (see optional_variants) also carries `shadows:`, those
    # variants' paths, which the exporter lists on the operation. Most
    # routes have none, and then the key is left out.
    #
    # A verb on a path that an earlier, unconstrained route already answers
    # is left out: Rails never dispatches it to the later route (see
    # drop_shadowed).
    #
    # A mounted Rails engine is part of the application: `mount Billing::Engine
    # => "/billing"` makes every route the engine draws a URL of the app, so
    # the audit's gate and the export must see them. With `engines: true`
    # (the default) each such mount is followed into the engine's own route
    # set, and the mount's path is put in front of every path found there,
    # token by token, so a mount under `scope "(:locale)"`, one at a
    # dynamic `at: ":tenant"` and one at "/" expand and join exactly as an
    # app route would. A route reached through a mount carries its position
    # as an Array, `[mount, route]` (`[3, 0, 5]` through an engine mounted in
    # an engine), where an app route carries a bare Integer; so one engine
    # mounted twice is two routes to its actions, as it is to a client. Only
    # a Rails engine is followed: a Sidekiq::Web or a proc has no route set
    # of ours to read and is skipped, as it always was. `engines: false`
    # reads the one route set alone, for a caller that concatenates the lists
    # of an app and its engines itself.
    #
    # Rails tries the routes in order with a mount standing where it is
    # drawn, so the engine's routes are judged in that one order with the
    # app's (see drop_shadowed): an app route ahead of the mount answers
    # before the engine is asked, an engine route that matches answers and
    # leaves an app route behind the mount unreached, and only a request the
    # engine has no route for goes on (X-Cascade). A mount's `via:` limits
    # the verbs it hands over: another verb is passed on, never answered by
    # the engine.
    #
    # A parameter the mount and an engine route both name (`/{id}/.../{id}`)
    # is not renamed: the template names it twice, the operation declares it
    # once, and the README says so.
    def rails_routes(app, engines: true)
      drop_shadowed(collect_routes(app.routes, engines: engines, prefixes: [Prefix.new([], [])], parents: [],
                                               visiting: [].freeze, reachable: true))
    end

    # What a route set mounted at one variant of its mount's path is led by.
    # `tokens` are the mount's path from the root (see join_paths).
    # `shadowed_by` are the paths of the variants Rails tries first, which
    # leave this one nothing that they accept: a mount at "/" under
    # `scope "(:locale)"` is matched as `/{locale}` before it is matched as
    # "/", so /posts is the locale "posts" asking for the engine's root, and
    # the engine's own /posts is not reached through the second variant. The
    # mount's path is matched as a whole, unanchored and with no way back
    # into it once the engine has been asked, so a variant that fits the
    # leading segments of a path takes it whether or not the engine has a
    # route for the rest.
    Prefix = Struct.new(:tokens, :shadowed_by)

    # The descriptors of one route set (`set`, anything with `routes`), each
    # path led by every one of `prefixes` (a Prefix for each variant of the
    # mounts above it, one empty one at the top) and each `route:` led by
    # `parents`. `reachable` is whether every mount above answers every
    # request for its path (see unconditional?); a route behind one that
    # does not may be passed over, so it hides nothing. `visiting` is the
    # route sets above this one, so an engine that mounts itself, or an app
    # and engine that mount each other, ends the walk instead of recursing
    # for good. Rails would loop on such a request too; the audit must not
    # hang on it.
    #
    # The descriptors still carry `unconditional:`; the caller runs
    # drop_shadowed over the whole list, mounts expanded in place.
    def collect_routes(set, engines:, prefixes:, parents:, visiting:, reachable:)
      visiting += [set]
      set.routes.each_with_index.flat_map do |route, index|
        id = parents.empty? ? index : parents + [index]
        requirements = route.requirements
        if engines && (mounted = mounted_routes(route)) && visiting.none? { |above| above.equal?(mounted) }
          found = collect_routes(mounted, engines: engines, prefixes: mount_prefixes(prefixes, route), parents: Array(id),
                                          visiting: visiting, reachable: reachable && unconditional?(route))
          # What the mount fills reaches the engine's requests too.
          mount_defaults = route_defaults(route)
          found = found.map { |d| d.merge(defaults: (mount_defaults + Array(d[:defaults])).uniq) } unless mount_defaults.empty?
          verbs = route.verb.to_s.downcase.split("|")
          next verbs.empty? ? found : found.select { |descriptor| verbs.include?(descriptor[:verb]) }
        end
        verb = route.verb.to_s
        controller, route_action, unaudited = route_target(route)
        next [] if controller.nil? && unaudited.nil?

        # `match ..., via: :all` leaves the verb EMPTY rather than listing
        # them, and skipping it hid an action that takes POST bodies from the
        # audit entirely. Expand it into the verbs it actually answers.
        verb = ALL_VERBS if verb.empty?

        variants = optional_variants(route.path.spec, requirements, prefixes)
        defaults = route_defaults(route)
        # Read once per route; drop_shadowed reads it, then strips it.
        unconditional = reachable && unconditional?(route)
        # One route can answer several verbs (`match via: [:patch, :put]`, and
        # the PATCH|PUT pair resources generates); documenting only the first
        # dropped the others from the export entirely. Verb by verb, then
        # variant by variant: drop_shadowed takes the first descriptor it
        # sees for a path and verb as the route Rails dispatches it to.
        verb.split("|").flat_map do |single|
          variants.flat_map do |path, shadows|
            route_actions(route, path, controller, route_action).map do |action, action_path|
              descriptor = { controller: controller, action: action,
                             verb: single.downcase, path: action_path, route: id, unconditional: unconditional }
              descriptor = descriptor.merge(defaults: defaults) unless defaults.empty?
              descriptor = descriptor.merge(unaudited: unaudited) if unaudited
              shadows.empty? ? descriptor : descriptor.merge(shadows: shadows)
            end
          end
        end
      end
    end

    # [controller key, action, unaudited] for a route, or nil when it is no
    # controller route (a Rack app such as Sidekiq::Web, or a lambda of the
    # app's own: skipped, as documented). `unaudited` is why a route that
    # does reach a controller cannot be listed per action, so the audit
    # reports it as a row of its own (Audit.unaudited_entries) and the
    # export leaves it out:
    # - :controller, for a `:controller` segment (`match ":controller/:action"`),
    #   whose requirement is a Regexp that names no controller;
    # - :endpoint, for a `Metal.action` lambda whose controller and action
    #   cannot be read back (see action_endpoint).
    def route_target(route)
      requirements = route.requirements
      controller = requirements[:controller]
      # Rails 6.1 drops the glob default from `requirements`, leaving nil, so
      # the segment itself is asked too.
      segment = route.path.respond_to?(:names) && route.path.names.include?("controller")
      return [nil, nil, :controller] if segment || !(controller.nil? || controller.is_a?(String))
      return (requirements[:action].nil? ? nil : [controller, requirements[:action], nil]) if controller

      action_endpoint(route)
    end

    # What `post "hook", to: HooksController.action(:receive)` (or a `mount`
    # of it) reaches. Rails gives such a route no :controller or :action
    # requirement; its endpoint is the lambda Metal.action builds (possibly
    # inside the controller's own middleware), which closes over the
    # controller class (its receiver) and the action's `name`. The lambda is
    # told apart from any other Proc by where it was defined, so a lambda of
    # the app's own stays skipped. The same on Rails 6.1 and 8.1. A lambda
    # from Metal that cannot be read back is [nil, nil, :endpoint]; nil is
    # any other endpoint.
    def action_endpoint(route)
      lambda = metal_lambda(route.app) if route.respond_to?(:app)
      return unless lambda

      begin
        owner = lambda.binding.receiver
        key = owner.controller_path if owner.is_a?(Class) && owner.respond_to?(:controller_path)
        name = lambda.binding.local_variable_get(:name)
        key.is_a?(String) && !key.empty? && name.respond_to?(:to_sym) ? [key, name.to_s, nil] : [nil, nil, :endpoint]
      rescue StandardError
        [nil, nil, :endpoint]
      end
    end

    # The Proc Metal.action built, found among the instance variables of an
    # endpoint and of what it holds: Rails's Constraints wrapper holds it as
    # `@app`, and a controller middleware holds it under any name it likes.
    # Only instance variables are read, never a method of the endpoint, and
    # the search is bounded, so an unrelated Rack app costs a few reads and
    # is never called. Anything that goes wrong is no such Proc.
    def metal_lambda(endpoint)
      seen = {}.compare_by_identity
      queue = [endpoint]
      64.times do
        node = queue.shift or return nil
        next if node.is_a?(Module) || seen[node]

        seen[node] = true
        return node if node.is_a?(Proc) && node.source_location&.first.to_s.end_with?("action_controller/metal.rb")

        queue.concat(node.instance_variables.map { |name| node.instance_variable_get(name) }) unless node.is_a?(Proc)
      end
      nil
    rescue StandardError
      nil
    end

    # [[action, path], ...] that one variant of a route reaches. Usually the
    # route's own action. A path with an `:action` segment (`post
    # "accounts/:action"`, `post "plain(/:action)"`) is every action its
    # controller has that the segment can take: the ones the `action:`
    # constraint allows, each with its name put in the path (Rails fills the
    # default `index` for the segment, which is not what a request for
    # /accounts/update reaches). A variant that leaves an optional segment
    # out reaches the route's default action. shortcut: the controller's
    # `action_methods` is the list, so an action reached only through
    # `action_missing` or an implicit template is not expanded; use explicit
    # routes for those.
    def route_actions(route, path, controller, action)
      # No controller (an unaudited route), or an endpoint route, whose
      # lambda takes no `:action` from the path.
      return [[action, path]] if controller.nil? || !route.requirements[:controller].is_a?(String)

      unless path.include?("{action}")
        action = route.defaults[:action] if action.is_a?(Regexp) && route.respond_to?(:defaults)
        return action.nil? || action.is_a?(Regexp) ? [] : [[action, path]]
      end

      # The concern's own public methods (permitted_params, ...) are hooks,
      # not actions the app wrote, and action_missing is a handler rather
      # than an action a client can name, so both are left out. A name goes
      # into the path percent-encoded (`admin?` is not valid in a template).
      listed = routed_controller(controller)&.action_methods.to_a -
               Permittable.public_instance_methods.map(&:to_s) - ["action_missing"]
      allowed = route.path.requirements[:action] if route.path.respond_to?(:requirements)
      listed.select { |name| allowed.nil? || name.match?(/\A(?:#{allowed})\z/) }
            .map { |name| [name, path.sub("{action}") { ERB::Util.url_encode(name) }] }
    end

    # The controller class a route's `controller:` key names, or nil.
    def routed_controller(key)
      return unless key.is_a?(String)

      found = ActiveSupport::Inflector.safe_constantize("#{ActiveSupport::Inflector.camelize(key)}Controller")
      found if found.is_a?(Class) && found.respond_to?(:action_methods)
    end

    # The names a route fills from its `defaults:` (`scope`, `resources` and
    # `mount` take them too), as strings. The router puts them into
    # path_parameters beside the URL's own, so the client cannot set them;
    # `controller` and `action` are the router's own keys and are left
    # out, as the runtime leaves them out of `unknown:`. `format` is left in:
    # a `defaults: { format: ... }` lands in path_parameters like any other
    # default, so a contract field of that name is filled by it. A
    # hand-built route that cannot say fills nothing.
    def route_defaults(route)
      return [] unless route.respond_to?(:defaults)

      route.defaults.keys.map(&:to_s) - %w[controller action]
    end

    # The Prefix of each variant of a mount's path under each of `prefixes`,
    # outermost mount first, and within a mount present before absent, which
    # is the order Rails' regexp tries them in. A variant is shadowed by every
    # variant ahead of it: those of the same mount, and (through the
    # `shadowed_by` it inherits) those of a mount above, judged where each
    # was matched.
    def mount_prefixes(prefixes, route)
      own = variant_tokens(route.path.spec, route.requirements)
      prefixes.flat_map do |above|
        own.each_with_index.map do |tokens, index|
          Prefix.new(join_paths(above.tokens, tokens),
                     above.shadowed_by + own.take(index).map { |earlier| join_paths(above.tokens, earlier) })
        end
      end
    end

    # The route set a mount route hands requests to, or nil for any other
    # route. Rails itself asks `route.app.engine?` (RoutesInspector does)
    # and reads the set off `rack_app`. A route that cannot answer, such as a
    # hand-built duck, is not a mount.
    def mounted_routes(route)
      return unless route.respond_to?(:app) && route.app.respond_to?(:engine?) && route.app.engine?

      engine = route.app.rack_app
      engine.routes if engine.respond_to?(:routes)
    end

    # `outer` then `inner`, as one path: the slash the mount ends in and the
    # one the inner path starts with are one slash, and a route to the
    # engine's root ("/") adds nothing to the mount's own path.
    def join_paths(outer, inner)
      inner = inner.drop(1) if outer.last == "/" && inner.first == "/"
      inner = [] if inner == ["/"] && !outer.empty?
      join_literals(outer + inner)
    end

    # A route parameter as optional_variants reads it: a `:name` segment or a
    # `*name` wildcard (`star`), with the regexp the route constrains it to,
    # if any.
    Param = Struct.new(:name, :constraint, :star) do
      # Journey's defaults: a segment stops at "/", "." and "?"; a wildcard
      # takes anything.
      def pattern
        constraint || (star ? /.+/m : %r{[^./?]+})
      end
    end

    # Journey's separators. A parameter never spans one, so variants are
    # compared token by token between them.
    SEPARATORS = %w[/ .].freeze

    # The optional group Rails appends to every route unless told otherwise.
    FORMAT_GROUP = "(.:format)".freeze

    # Every concrete path a route stands for, each mapped to the paths of the
    # same-shaped variants it stands in for (usually none):
    # `archive(/:year(/:month))` → `/archive`, `/archive/{year}`,
    # `/archive/{year}/{month}`.
    #
    # Rails matches a URL against the route's regexp, which tries each group
    # present before absent, left to right, and binds the URL to the first
    # variant whose segments accept it. Variants are enumerated in that
    # order, and one is dropped when an earlier variant accepts every URL it
    # would (shadowed?). So `x(/:a)(/:b)` drops `/x/{b}` (`/x/foo` is :a),
    # and `x(/:a)(/new)` drops `/x/new`, which Rails reads as :a = "new".
    # Constraints count: with `a: /\d+/`, "new" fails :a, so there `/x/new`
    # is a real URL and stays.
    #
    # The same constraint makes `/x/foo` :b in `x(/:a)(/:b)`, so `/x/{b}` is
    # real beside `/x/{a}`. OpenAPI forbids two templates that differ only in
    # variable names, so the one Rails tries first is kept and the other is
    # named in its shadows rather than emitted. Distinct shapes are both
    # kept; OpenAPI allows `/x/new` beside `/x/{a}`.
    #
    # Before any of that, a variant that is no request path of its own is
    # dropped (request_path?). An absent group at the start of a route
    # leaves them: `/(:locale)(/:theme)` without :locale is `//{theme}`,
    # but Rails squeezes `GET //dark` to `GET /dark`, which binds :locale
    # (or, constrained away from it, no route at all); and
    # `(/:locale(/:region))` with nothing present is empty, so the route
    # does not answer `GET /`.
    #
    # The list is then reversed, which puts every group's ABSENT variant
    # first at every nesting level, the order the document lists them in.
    # The variants of one route share an operation, and it is the operationId
    # dedupe (assign_unique_operation_ids), not this expansion, that makes
    # their ids unique. It ranks the shallowest path first whatever order the
    # variants arrive in, so `/posts` keeps `posts_create` and
    # `/{locale}/posts` takes the suffix.
    #
    # The spec is walked as the tree Journey parsed, node by node, not as its
    # string: `to_s` prints an escaped parenthesis in a literal as a bare
    # one, which a string scan then read as a group. A Journey-shaped stand-in
    # may carry a String spec instead (string_variants).
    #
    # `prefixes` are the Prefix of each variant of the mounts the route sits
    # under (one empty one, none, by default). Each is put in front of every
    # variant, the mount's variants outermost, which is the order Rails'
    # regexp tries them in; a path a mount variant ahead of its own takes
    # first is left out (see Prefix), and the shadowing above then judges the
    # rest.
    def optional_variants(spec, requirements = {}, prefixes = [Prefix.new([], [])])
      # The route's own variants are judged before a mount's path is put in
      # front of them: an empty one (`(:locale(/:region))` with nothing
      # present) is no request path, but joined onto a mount it would read as
      # the mount's own path, which Rails does not hand to that route.
      own = variant_tokens(spec, requirements).select { |tokens| request_path?(tokens) }
      variants = prefixes.flat_map do |prefix|
        own.map { |tokens| join_paths(prefix.tokens, tokens) }
           .reject { |joined| prefix.shadowed_by.any? { |earlier| shadowed?(earlier, joined.first(earlier.length)) } }
      end
      # No group, no choice: nothing for one variant to shadow.
      return { render(variants.first) => [] } if variants.one?

      kept = {}
      first_of_shape = {}
      # Such a variant matches no request, so it shadows nothing either.
      variants = variants.select { |tokens| request_path?(tokens) }
      variants.each_with_index do |tokens, index|
        next if variants.take(index).any? { |earlier| shadowed?(earlier, tokens) }

        path = render(tokens)
        twin = (first_of_shape[path.gsub(/\{\w+\}/, "{}")] ||= path)
        if twin == path
          kept[path] ||= []
        else
          kept[twin] << path
        end
      end
      kept.to_a.reverse.to_h
    end

    # The variants of a path spec, each a list of tokens with adjacent text
    # joined (see join_literals), before any is dropped as shadowed.
    def variant_tokens(spec, requirements)
      variants = if spec.respond_to?(:type)
                   tree_variants(spec, requirements)
                 else
                   string_variants(spec.to_s.sub(FORMAT_GROUP, ""), requirements).first
                 end
      variants.map { |tokens| join_literals(tokens) }
    end

    # A Journey tree's variants, each a list of tokens: literal text and
    # Param. A group yields its contents' variants, then the empty one —
    # present before absent, as Rails' regexp tries them — except the
    # `(.:format)` group, which is left out. The node types are the same from
    # Rails 6.1 to 8.1; OR is not reachable through the routing DSL (which
    # escapes "|") but is read as its alternatives, in order.
    def tree_variants(node, requirements)
      case node.type
      when :CAT
        tree_variants(node.left, requirements).product(tree_variants(node.right, requirements))
                                              .map { |left, right| left + right }
      when :GROUP
        node.to_s == FORMAT_GROUP ? [[]] : tree_variants(node.left, requirements) + [[]]
      when :OR then node.children.flat_map { |child| tree_variants(child, requirements) }
      when :SYMBOL then [[param(node.name, false, requirements)]]
      when :STAR then [[param(node.name, true, requirements)]]
      else [[node.left.to_s]] # LITERAL, SLASH, DOT
      end
    end

    # tree_variants for a String spec, from `pos` to the `)` closing the
    # group at `depth` (or the end); returns the variants and the position
    # after them. Journey's escapes hold: `\(`, `\)` and `\:` are literal
    # text. A parenthesis with no partner raises: the old scan stopped at an
    # unmatched `)` and returned what it had read, so `/un)matched` was
    # documented as `/un` without a word.
    def string_variants(spec, requirements, pos = 0, depth = 0)
      variants = [[]]
      while pos < spec.length
        case (char = spec[pos])
        when "("
          inner, pos = string_variants(spec, requirements, pos + 1, depth + 1)
          variants = variants.product(inner + [[]]).map { |left, right| left + right }
          next
        when ")"
          raise ArgumentError, "unbalanced \")\" in route path #{spec.inspect}" if depth.zero?

          return [variants, pos + 1]
        when "\\"
          pos += 1
          token = spec[pos].to_s
        when ":", "*"
          name = spec[(pos + 1)..][/\A\w+/]
          token = name ? param(name, char == "*", requirements) : char
          pos += name.length if name
        else
          token = char
        end
        variants.each { |variant| variant << token }
        pos += 1
      end
      raise ArgumentError, "unbalanced \"(\" in route path #{spec.inspect}" unless depth.zero?

      [variants, pos]
    end

    def param(name, star, requirements)
      constraint = requirements[name.to_sym]
      Param.new(name, constraint.is_a?(Regexp) ? constraint : nil, star)
    end

    # Adjacent literal text joined into one token per run between
    # separators, so two variants line up token by token whichever nodes or
    # characters their text came from.
    def join_literals(tokens)
      tokens.each_with_object([]) do |token, joined|
        next if token == ""

        if [token, joined.last].all? { |text| text.is_a?(String) && !SEPARATORS.include?(text) }
          joined[-1] = joined.last + token
        else
          joined << token
        end
      end
    end

    def render(tokens)
      path = tokens.map { |token| token.is_a?(Param) ? "{#{token.name}}" : token }.join
      path.empty? ? "/" : path
    end

    # Whether a variant could be a request's path. Rails normalizes the
    # path before it matches any route (Journey::Router::Utils.
    # normalize_path, from 6.1 to 8.1): it is given a leading "/", and every
    # run of slashes is squeezed to one. So a variant that does not start
    # with "/", or that holds two in a row, is matched by no request: the
    # URL a client would build from it reaches the router as another path.
    def request_path?(tokens)
      tokens.first == "/" && tokens.each_cons(2).none? { |pair| pair == %w[/ /] }
    end

    # Whether Rails, trying `earlier` first, leaves `later` no URL: wherever
    # `later` has a token, `earlier` accepts everything it does. Text must be
    # equal; a parameter accepts text its pattern matches whole, and another
    # parameter when it is itself unconstrained (a segment never takes a
    # wildcard's slashes) or constrained by the same regexp. Two different
    # constraints are taken to leave `later` reachable, which keeps a
    # variant rather than dropping a real one.
    def shadowed?(earlier, later)
      earlier.length == later.length && earlier.zip(later).all? { |mine, theirs| accepts?(mine, theirs) }
    end

    def accepts?(mine, theirs)
      return mine == theirs unless mine.is_a?(Param)

      pattern = mine.pattern
      return Regexp.new("\\A(?:#{pattern.source})\\z", pattern.options).match?(theirs) if theirs.is_a?(String)
      return mine.constraint == theirs.constraint if mine.constraint

      mine.star || !theirs.star
    end

    def controller_key(controller)
      return controller.controller_path if controller.respond_to?(:controller_path)

      controller.name
    end
  end
end
