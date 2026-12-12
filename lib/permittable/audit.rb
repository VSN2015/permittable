require "permittable/open_api"

module Permittable
  # Contract COVERAGE — the fourth reader of the registry, and the one that
  # answers a question none of the others can: what is *not* covered?
  #
  # A controller declaring `permit_params :create` looks adopted. If it also
  # answers PATCH, that action is validating nothing, and nothing in the gem
  # said so — the generator only notices controllers with no contract at all,
  # and the OpenAPI exporter documents what exists rather than what is
  # missing. The audit crosses the registry with the ROUTE SET, so a
  # half-covered controller is as visible as an uncovered one.
  #
  #   bin/rails permittable:audit           # the table, plus a summary
  #   bin/rails permittable:audit[strict]   # ...and exit 1 if a write action
  #                                         #    is unguarded (a CI gate)
  #
  # What is not the app's to guard — ActiveStorage's direct uploads, a
  # catch-all 404 — is left out with Permittable.audit_ignore, and every
  # controller whose source is outside Rails.root is left out by default.
  # Either way it leaves the counts and [strict], never the report.
  #
  # Plain Ruby over the frozen registry and a list of route descriptors (the
  # same `{ controller:, action:, verb:, path: }` shape OpenAPI.rails_routes
  # produces, plus the optional `route:` it tags each one with), so it is
  # unit-testable without Rails. Unlike the exporter it
  # reports the EFFECTIVE mode: an audit runs inside the app that sets
  # `Permittable.mode`, so it can resolve what the exporter deliberately
  # cannot.
  module Audit
    module_function

    # Verbs that carry a request body — the ones where "no contract" means
    # untrusted input reaching the action unchecked. A GET without a contract
    # is usually fine; a POST without one is the finding.
    BODY_VERBS = %w[post put patch].freeze

    # Why an entry is left out of the counts, keyed as Entry#ignored holds it,
    # with the heading its section of the report carries. Listed in this
    # order: what the app chose to ignore first, then what it got by default.
    IGNORE_REASONS = {
      configured: "Ignored by Permittable.audit_ignore (left out of the counts above):",
      outside_root: "Ignored as outside the app root (set Permittable.audit_ignore_outside_root = false to audit them):"
    }.freeze

    # What an entry's `inert` reason reads as in the table.
    INERT_NOTES = {
      no_callbacks: "contract cannot run: controller lacks AbstractController::Callbacks (no before_action)",
      skipped: "request not checked before the action: skip_before_action :enforce_params_contract took its " \
               "before_action off this action (checked only if the action reads permitted_params)",
      conditional: "request may not be checked before the action: skip_before_action :enforce_params_contract is " \
                   "conditional (if:/unless:) and the audit cannot evaluate the condition " \
                   "(checked only if the action reads permitted_params)"
    }.freeze

    # A lazy rule is covered (it counts for [strict]) but nothing runs it
    # before the action, so the table must not call it `enforce`.
    LAZY_NOTE = "lazy — checked only if the action reads permitted_params".freeze

    # One routed action, paired with the rule a request for it would resolve
    # through (nil when nothing covers it — including when the controller
    # never included the concern, which is exactly the case worth finding).
    #
    # `missing_action` marks a route to an action the controller does not
    # define — see Audit.missing_action?. `inert` marks one whose rule exists
    # but cannot run, so `rule` is nil and the action is uncovered: the reason,
    # :no_callbacks, :skipped or :conditional — see Audit.inert_reason. `route` identifies the route the
    # path came from (nil for a hand-built descriptor, which is then its own
    # route); see `summary`. `ignored` is why the entry is left out of the
    # counts — a key of IGNORE_REASONS — or nil when it is audited. `controller`
    # is the route's key; `aliases` the other names an ignore entry may call the
    # controller by (see ignore_names).
    Entry = Struct.new(:controller, :action, :verb, :path, :rule, :missing_action, :route, :ignored, :inert, :unaudited,
                       :aliases, keyword_init: true) do
      def covered?
        !rule.nil?
      end

      def missing_action?
        missing_action == true
      end

      def ignored?
        !ignored.nil?
      end

      def inert?
        !inert.nil?
      end

      # The mode this action would actually run in, rule-level declaration
      # first and the app-wide default behind it.
      def mode
        rule && (rule[:mode] || Permittable.mode)
      end

      # An enforce-mode rule without `enforce: true`: no before_action checks
      # it, so it validates only when the action reads permitted_params.
      def lazy?
        covered? && mode == :enforce && !rule[:enforce]
      end

      def model
        rule && rule[:model]
      end

      def unknown
        rule && rule[:unknown]
      end

      def body?
        BODY_VERBS.include?(verb.to_s.downcase)
      end
    end

    # Every routed action of every given controller, sorted for stable output.
    # Pass ALL controllers, not just the ones including Permittable — a
    # controller that never included it is unguarded, which is the point.
    #
    # Ignored actions are returned too, marked with why (Entry#ignored):
    # `ignore:` is the Permittable.audit_ignore list, and `root:` the app
    # root a controller's source must be inside (see app_root; nil ignores
    # nothing on that ground). Both default to the app's own configuration,
    # as `mode` does.
    def entries(controllers:, routes:, ignore: Permittable.audit_ignore, root: app_root)
      routes = routes.to_a
      resolved = route_key_resolver
      taken = taken_keys(controllers, routes)
      own = controllers.flat_map do |c|
        controller_entries(c, routes, ignore: ignore, root: root, resolved: resolved, taken: taken)
      end
      (own + unaudited_entries(routes, ignore))
        .sort_by { |entry| [entry.controller, entry.path, entry.verb.to_s] }
    end

    # What a route the audit cannot list per action is listed under is
    # Permittable::UNAUDITED_KEYS (a key of the descriptor's `unaudited:`):
    # what Permittable.audit_ignore names to leave it out.
    #
    # What such a row says in place of "no contract".
    UNAUDITED_NOTES = {
      controller: "dynamic :controller route — not audited, replace it with explicit routes",
      endpoint: "endpoint route — not audited, replace it with a `controller#action` route"
    }.freeze

    # A route with a `:controller` segment reaches whichever controller the
    # client names, so its actions cannot be listed (see OpenAPI.route_target).
    # It is a row of its own, and an uncovered one: a body verb on it fails
    # [strict], since the audit cannot say what it reaches.
    def unaudited_entries(routes, ignore)
      routes.select { |route| route[:unaudited] }.map do |route|
        key = UNAUDITED_KEYS.fetch(route[:unaudited])
        Entry.new(controller: key, action: "*", verb: route[:verb], path: route[:path], route: route[:route],
                  ignored: configured_ignore(key, nil, ignore), unaudited: route[:unaudited])
      end
    end

    # The app's own choice outranks the default: a controller that is both
    # configured and outside the root is reported as configured, so its entry
    # counts as matched (see unmatched_ignores) — the README's own example
    # names ActiveStorage, which the default already covers. The location is
    # looked up once per controller, not once per route.
    def controller_entries(controller, routes, ignore: Permittable.audit_ignore, root: app_root,
                           resolved: route_key_resolver, taken: [])
      missing = missing_lookup(controller)
      outside = :outside_root if outside_root?(controller, root)
      names = ignore_names(controller, taken)
      routed_to(controller, routes, resolved).map do |route|
        key = route[:controller].to_s
        action = route[:action].to_s
        rule = rule_for(controller, action)
        inert = inert_reason(controller, rule, action)
        Entry.new(controller: key, action: action, verb: route[:verb], path: route[:path],
                  rule: (rule unless inert), missing_action: missing[action], route: route[:route],
                  ignored: configured_ignore([key, *names], action, ignore) || outside, inert: inert, aliases: names)
      end
    end

    # The routes Rails sends to `controller`: it constantizes the route's
    # `controller:` key, so a key naming a controller class belongs to that
    # class by identity, not to whichever class reports the key as its
    # controller_path, which a class may override
    # (`def self.controller_path = "posts"`) without changing where the router
    # dispatches. A key naming no controller class (a hand-built descriptor)
    # falls back to the controller_path. `resolved` is a route_key_resolver,
    # so each distinct key is constantized once per audit, not once per
    # controller (a miss under the classic autoloader goes to disk).
    def routed_to(controller, routes, resolved)
      path = OpenAPI.controller_key(controller) || controller.inspect
      routes.select do |route|
        key = route[:controller].to_s
        (found = resolved[key]) ? found.equal?(controller) : key == path
      end
    end

    # route key => the controller class it names, or nil; asked once per key.
    def route_key_resolver
      Hash.new { |memo, key| memo[key] = OpenAPI.routed_controller(key) }
    end

    # Why `rule` is declared on `controller` but may not run for `action`, or
    # nil when it does: the gem's before_action is not in the controller's
    # callback chain, or is skipped for that action, while the rule validates
    # from that callback (an `enforce: true` rule, or one in monitor mode by
    # its own mode: or the app-wide Permittable.mode). One of
    # - :no_callbacks: a bare ActionController::Metal controller without
    #   AbstractController::Callbacks at its `permit_params`, where the gem
    #   never registered it (a callbacks module included afterwards does not
    #   undo that);
    # - :skipped: `skip_before_action :enforce_params_contract` took it out of
    #   this class's chain and its subclasses' (permit_params does not register
    #   it a second time), or its only:/except: name this action;
    # - :conditional: a skip with if:/unless: that could reach this action,
    #   whose condition the audit does not evaluate, since that is host code.
    # permit_params raises for the first at class load, but reads only the
    # rule's own mode, since the app-wide one is often set after the class
    # loads; the effective mode is judged here. Such an action is audited as
    # uncovered rather than as the monitored or enforced one it claims to be.
    #
    # The conditions of a skip are read from the record Permittable::SkipRecorder
    # keeps of the `skip_before_action` call, and apply only while the callback
    # in the chain is the one that call left. A skip made with `skip_callback`
    # directly, or a `before_action :enforce_params_contract` of the host's own
    # with conditions, is not seen unless it removed the callback outright.
    def inert_reason(controller, rule, action)
      return unless rule && (rule[:enforce] || (rule[:mode] || Permittable.mode) == :monitor)
      return :no_callbacks if never_registered?(controller)
      return unless controller.respond_to?(:_process_action_callbacks)

      callback = controller._process_action_callbacks.find { |c| c.kind == :before && c.filter == :enforce_params_contract }
      callback ? skip_reason(controller, callback, action) : :skipped
    end

    def skip_reason(controller, callback, action)
      held = controller.permittable_skips if controller.respond_to?(:permittable_skips)
      return unless held && held[:callback].equal?(callback)

      effects = held[:skips].map { |skip| skip_effect(skip, action) }
      effects.include?(:skipped) ? :skipped : effects.compact.first
    end

    # What one skip does to `action`, as Rails composes it: each skip adds its
    # only: and except: to the callback as conditions that must all hold, so
    # the action is skipped when it is in only: or outside except:. An if: or
    # unless: makes it :conditional wherever only:/except: do not skip it.
    def skip_effect(skip, action)
      named = skip[:only]&.include?(action) || (skip[:except] && !skip[:except].include?(action))
      return :skipped if named || (skip[:only].nil? && skip[:except].nil? && !skip[:conditional])

      :conditional if skip[:conditional]
    end

    def never_registered?(controller)
      defined?(::ActionController::Metal) && controller.is_a?(Class) && controller < ::ActionController::Metal &&
        !(controller.respond_to?(:permittable_callback_registered) && controller.permittable_callback_registered)
    end

    # module_function made public singleton copies of these; they are this
    # module's own steps, not API.
    private_class_method :inert_reason, :skip_reason, :skip_effect, :never_registered?

    # Why `controller` — or one of its actions — is left out of the audit and
    # of permittable:generate: :configured (Permittable.audit_ignore names the
    # controller, or "controller#action"), :outside_root, or nil. The
    # generator asks per action; see Generator.targets.
    # `taken` is the route keys the app already uses (see taken_keys).
    def ignore_reason(controller, action = nil, ignore: Permittable.audit_ignore, root: app_root, taken: [])
      configured_ignore(ignore_names(controller, taken), action, ignore) ||
        (:outside_root if outside_root?(controller, root))
    end

    # `keys` are the names a controller goes by: an ignore entry naming any of
    # them, or "name#action", applies.
    def configured_ignore(keys, action, ignore)
      keys = Array(keys)
      :configured if keys.any? { |key| ignore.include?(key) || (action && ignore.include?("#{key}##{action}")) }
    end

    # The names an ignore entry may call a controller by: the route key Rails
    # dispatches on (the audit's row key, `admin/posts` for
    # Admin::PostsController) and its controller_path, which a class may
    # override (`def self.controller_path = "posts"`). Both tools accept either,
    # except a controller_path that is the route key of another controller
    # (`taken`): that entry names the other one, so it must not also silence
    # this one.
    def ignore_names(controller, taken = [])
      path = OpenAPI.controller_key(controller) || controller.inspect
      [route_key_for(controller), (path unless taken.include?(path))].compact.uniq
    end

    # The route keys of the app: those its routes name and those its
    # controllers answer to.
    def taken_keys(controllers, routes)
      routes.to_set { |route| route[:controller].to_s }.merge(controllers.map { |c| route_key_for(c) })
    end

    # The key a route names `controller` by: its class name, the inverse of the
    # constantize Rails does, else its controller_path (an anonymous class, or
    # a stand-in whose name says nothing). A route that reaches the class by
    # its overridden path while its key does not constantize is the one case
    # where this differs from that row's key; such a class is stale-named by
    # its class, which is also where the fix is made.
    def route_key_for(controller)
      name = controller.respond_to?(:name) ? controller.name : nil
      return name.delete_suffix("Controller").underscore if name&.end_with?("Controller")

      OpenAPI.controller_key(controller) || controller.inspect
    end

    # The ignore entries no routed action answers to — a controller that is
    # not routed, an action it does not route, or a typo of either. Ignored
    # entries count as matches: the question is whether the entry names
    # something, not whether it was the only reason that something was
    # ignored.
    def unmatched_ignores(entries, ignore: Permittable.audit_ignore)
      ignore.reject do |item|
        key, action = item.split("#", 2)
        entries.any? do |entry|
          ([entry.controller] + Array(entry.aliases)).include?(key) && (action.nil? || entry.action == action)
        end
      end
    end

    # Loads every controller the way Rails' own boot does. The classic
    # autoloader's `Rails.application.eager_load!` covers the app's own
    # eager_load_paths only (Rails 6.1), so an in-app or mounted engine's
    # controllers stayed unloaded and the tasks skipped them; the namespaces
    # hold the app and every engine. Zeitwerk's `eager_load!` already loads
    # every autoloader (autoload-only paths too), so it stays the first call.
    def eager_load_app!
      ::Rails.application.eager_load!
      return if !::Rails.respond_to?(:autoloaders) || ::Rails.autoloaders.zeitwerk_enabled?

      ::Rails.application.config.eager_load_namespaces.each(&:eager_load!)
    end

    # Every controller class a Rails route can reach, for the rake tasks:
    # ActionController::Metal and everything below it. The tasks used to
    # collect ActionController::Base and ::API descendants only, so a bare
    # Metal controller — the usual shape of a lean webhook endpoint, and a
    # host this gem supports — had no audit row, never counted against
    # [strict], and its contracts were missing from the export. Base and API
    # themselves are Metal descendants too; they are the framework's abstract
    # bases, which no route names, and the old lists never held them.
    # Anonymous classes cannot be routed to, so only named ones are kept.
    #
    # `descendants` only holds classes that have been loaded, and a framework
    # controller is autoloaded: Rails::HealthController behind `/up` is a
    # registered constant until something touches it, so it had no row. Pass
    # the route descriptors and every controller a route names is loaded and
    # added — it is the route's own controller. A constant that does not exist,
    # or is not a controller class, is left out rather than raised on.
    def rails_controllers(routes = [])
      return [] unless defined?(::ActionController::Metal)

      frameworks = %w[ActionController::Base ActionController::API]
      loaded = ::ActionController::Metal.descendants + routed_controllers(routes)
      loaded.uniq.select { |controller| controller.name && !frameworks.include?(controller.name) }
    end

    # The controller classes the routes' `controller:` keys name, constantized
    # (loading an autoloaded one). `safe_constantize` answers nil for a missing
    # constant and raises on anything else — an error inside the controller's
    # own file is the app's to see, so nothing more is rescued here. A key that
    # names no constant, or one that is not an ActionController::Metal class,
    # yields nothing.
    def routed_controllers(routes)
      routes.map { |route| route[:controller].to_s }.reject(&:empty?).uniq.filter_map do |key|
        found = ActiveSupport::Inflector.safe_constantize("#{ActiveSupport::Inflector.camelize(key)}Controller")
        found if found.is_a?(Class) && found < ::ActionController::Metal
      end
    end

    # The root a controller's source must be inside to be audited:
    # Rails.root, unless Permittable.audit_ignore_outside_root is off — or nil
    # without Rails, where there is no app to be outside of.
    def app_root
      return nil unless Permittable.audit_ignore_outside_root
      return nil unless defined?(::Rails) && ::Rails.respond_to?(:root)

      ::Rails.root&.to_s
    end

    # Whether `controller` is an engine's or a gem's rather than the app's:
    # its source is outside `root`, or inside a directory gems are installed
    # in — `bundle config path vendor/bundle`, which CI caches and Docker
    # images commonly use, puts every gem inside the app's root, and
    # ActiveStorage's controller is no more the app's for being there. A gem
    # directory that holds the root itself (a GEM_HOME set to the app, or to
    # a parent of it) says nothing about which side a file is on, so it is
    # not consulted — otherwise every app controller would read as a gem's
    # and [strict] would pass on nothing. A controller that cannot be located
    # is audited: for a gate, a false alarm beats a missed endpoint.
    def outside_root?(controller, root)
      return false if root.nil?

      path = source_path(controller)
      return false if path.nil?

      !within?(path, root) || Gem.path.any? { |dir| within?(path, dir) && !within?(root, dir) }
    end

    # Where `controller` is defined: its constant's own definition (the
    # `class` line — reopening a gem's controller in app/ does not move it),
    # or, for a class whose constant cannot be found, the first of its own
    # methods that has a location. nil when neither says.
    #
    # A constant that is registered for autoload but not loaded reports the
    # `autoload` call instead — never the case here, since only loaded
    # classes have descendants to audit.
    def source_path(controller)
      name = controller.name if controller.respond_to?(:name)
      located = begin
        # [] for a constant defined in C, so `first` is nil there too.
        Object.const_source_location(name)&.first if name.is_a?(String) && !name.empty?
      rescue NameError
        nil
      end
      located || method_source_path(controller)
    end

    def method_source_path(controller)
      return nil unless controller.is_a?(Module)

      methods = controller.instance_methods(false) + controller.private_instance_methods(false)
      methods.lazy.filter_map { |name| controller.instance_method(name).source_location&.first }.first
    end

    # Whether `path` is `dir` or inside it, compared both as written and with
    # symlinks resolved: Rails.root is a realpath, and on macOS a tmpdir under
    # /var is really under /private/var — either side alone can disagree with
    # the other, and an app controller misread as outside the root would drop
    # out of [strict]. A form that cannot be resolved (a path that does not
    # exist) is compared as written only.
    def within?(path, dir)
      [[File.expand_path(path), File.expand_path(dir)], [realpath(path), realpath(dir)]].any? do |file, base|
        file && base && (file == base || file.start_with?(File.join(base, "")))
      end
    end

    def realpath(path)
      File.realpath(path)
    rescue SystemCallError
      nil
    end

    # action => missing?, answered once per action: a `via: :all` route is
    # up to five entries for one action (fewer when an earlier, unconstrained
    # route already answers some of its verbs on that path, see
    # OpenAPI.drop_shadowed), and each resolver call builds a controller.
    # The action list is read once per controller, not once per route.
    def missing_lookup(controller)
      listed = listed_actions(controller)
      Hash.new { |memo, action| memo[action] = missing_action?(controller, action, listed) }
    end

    # Normalised like OpenAPI.documented_actions: a duck listing Symbols would
    # otherwise be missing every action, and strict would pass everything.
    # nil when the controller cannot list its actions.
    def listed_actions(controller)
      controller.action_methods.to_set(&:to_s) if controller.respond_to?(:action_methods)
    end

    # `resources :posts` routes all seven actions whether or not the
    # controller defines them, and Rails 404s the ones it does not — so an
    # undefined `create` is no unguarded input, and failing a strict run over
    # it was a false positive. Labelled rather than dropped, so the reader
    # still sees the route. A controller that cannot list its actions is
    # assumed to have them all.
    def missing_action?(controller, action, listed = listed_actions(controller))
      return false if listed.nil? || listed.include?(action)

      !dispatchable?(controller, action)
    end

    # action_methods is not all Rails dispatches: an `action_missing` handler
    # takes every unlisted action, and ImplicitRender renders a template with
    # no method behind it — both with the body parsed, so both are input.
    # Rather than re-derive that, ask Rails's own resolver: method_for_action
    # is nil exactly when dispatch would raise ActionNotFound (the same
    # private method, unchanged from 6.1 to 8.1). It needs no request. A
    # plain-Ruby duck has no resolver, so its action list is the answer; a
    # resolver that raises is inconclusive, so assume the action exists: for
    # a gate, a false alarm beats a missed endpoint.
    def dispatchable?(controller, action)
      return false unless controller.is_a?(Class) &&
                          (controller.method_defined?(:method_for_action) ||
                           controller.private_method_defined?(:method_for_action))

      begin
        !controller.new.send(:method_for_action, action).nil?
      rescue StandardError
        true
      end
    end

    def rule_for(controller, action)
      controller.respond_to?(:permit_rule_for) ? controller.permit_rule_for(action) : nil
    end

    # { controller => [action, ...] } for contracts declared against actions
    # no route reaches, or that a route reaches but Rails would 404 — either
    # way a renamed or deleted action leaving its contract behind. The second
    # kind is in no summary bucket, so without this it would vanish from the
    # report's conclusions. Catch-all rules declare no actions, so they never
    # appear here.
    #
    # Judged per RULE, not per class: permittable_contracts is a
    # class_attribute, so a subclass carries every rule its parent declared,
    # and judging each class alone listed a shared base (routed to nothing)
    # and every subclass routed to a different slice of its actions. A rule's
    # action is stale only when NO controller carrying that rule reaches it —
    # the class that declared it, or any descendant among `controllers:` — and
    # it is listed once, under the declaring class, where the fix is made.
    # Counting only the rules a class added itself would not do: the shared
    # base still has no routes. Shadowing is not judged: an action some
    # carrier reaches is not stale, even if that carrier declares its own rule
    # for it, just as a rule redeclared within one class never was.
    def stale(controllers:, routes:)
      routes = routes.to_a
      resolved = route_key_resolver
      reaches = Hash.new { |memo, controller| memo[controller] = reach_lookup(controller, routes, resolved) }
      carriers(controllers).each_with_object({}) do |(rule, held_by), found|
        declarer = declaring_class(held_by.first, rule)
        holders = held_by | [declarer]
        left = rule[:actions].reject { |action| holders.any? { |controller| reaches[controller][action] } }
        next if left.empty?

        key = route_key_for(declarer)
        found[key] = (found.fetch(key, []) + left).uniq
      end
    end

    # rule => the given controllers carrying it, in first-seen order. Keyed by
    # IDENTITY: permit_params hands a subclass its parent's rule objects, while
    # two classes declaring the same fields build equal but distinct rules.
    def carriers(controllers)
      controllers.each_with_object({}.compare_by_identity) do |controller, held|
        next unless controller.respond_to?(:permittable_contracts)

        controller.permittable_contracts.each { |rule| (held[rule] ||= []) << controller }
      end
    end

    # action => whether a request for it reaches `controller`: routed there,
    # and not to an action Rails would 404. Lazy, so the resolver is asked
    # only about actions some contract declares.
    def reach_lookup(controller, routes, resolved = route_key_resolver)
      routed = routed_to(controller, routes, resolved).to_set { |route| route[:action].to_s }
      missing = missing_lookup(controller)
      Hash.new { |memo, action| memo[action] = routed.include?(action) && !missing[action] }
    end

    # The highest ancestor still carrying `rule` — the class whose
    # permit_params declared it, whether or not it was among `controllers:`.
    def declaring_class(controller, rule)
      controller = controller.superclass while controller.respond_to?(:superclass) && carries?(controller.superclass, rule)
      controller
    end

    def carries?(controller, rule)
      controller.respond_to?(:permittable_contracts) && controller.permittable_contracts.any? { |held| held.equal?(rule) }
    end

    # The numbers worth putting in a CI log. `uncovered_with_body` is the one
    # that should be zero; `unguarded_models` counts covered actions whose
    # rule declares no `model:`, so no schema-drift guard runs for them.
    #
    # Counted per route and verb rather than per row: `scope "(:locale)"`
    # expands one route into two paths, both listed in the table, and one
    # unguarded POST must not count as two. Only a route's OWN variants
    # collapse — `post "/users"` and `post "/admin/users"` are two ways into
    # users#create, two gaps if neither is covered, and `[strict]` must see
    # both.
    #
    # An action the controller does not define takes no body, and a contract
    # left on one guards nothing, so it is counted as `missing_actions` and in
    # no other bucket — the buckets stay disjoint and still add up to `actions`.
    #
    # An ignored entry (Entry#ignored) is in none of the counts, so it never
    # fails [strict]; `format` lists it in a section of its own instead.
    def summary(entries)
      entries = routed(entries.reject(&:ignored?))
      found, missing = entries.partition { |e| !e.missing_action? }
      {
        actions: entries.length,
        enforced: found.count { |e| e.mode == :enforce && !e.lazy? },
        lazy: found.count(&:lazy?),
        monitored: found.count { |e| e.mode == :monitor },
        uncovered: found.count { |e| !e.covered? },
        uncovered_with_body: found.count { |e| !e.covered? && e.body? },
        unguarded_models: found.count { |e| e.covered? && e.model.nil? },
        missing_actions: missing.length
      }
    end

    # One entry per route and verb, in the entries' own order. `route` is a
    # position within ONE rails_routes call, so it is keyed with the
    # controller and action: an app's list concatenated with an engine's
    # reuses the same small integers for unrelated routes. An entry with no
    # `route` (a hand-built descriptor) is its own route.
    def routed(entries)
      entries.uniq { |e| e.route.nil? ? e.object_id : [e.controller, e.action, e.route, e.verb.to_s.downcase] }
    end

    # The human-readable report: one block per controller, then the summary,
    # then anything stale. The table and the summary cover the audited
    # entries; what was ignored follows in sections of its own, then any
    # ignore entry that matched nothing — `unmatched` defaults to checking
    # Permittable.audit_ignore, the list `entries` defaults to.
    #
    # With no routed action at all there is no table or summary, but the
    # stale and unmatched sections still follow: that is when a contract no
    # route reaches, or an ignore entry naming nothing, most needs saying.
    def format(entries, stale: {}, unmatched: unmatched_ignores(entries))
      ignored, audited = entries.partition(&:ignored?)
      out = entries.empty? ? ["Permittable audit: no routed actions to report."] : table_lines(audited)
      out << stale_lines(stale) unless stale.empty?
      out << ignored_lines(ignored) unless ignored.empty?
      out << unmatched_lines(unmatched) unless unmatched.empty?
      "#{out.join("\n")}\n"
    end

    def table_lines(entries)
      entries.group_by(&:controller).map { |key, group| controller_block(key, group) } <<
        summary_lines(summary(entries), rows: entries.length)
    end

    def controller_block(key, group)
      rows = group.map do |entry|
        "  #{entry.verb.to_s.upcase.ljust(6)} #{entry.path.ljust(34)} #{entry.action.ljust(12)} #{status(entry)}"
      end
      "#{key}\n#{rows.join("\n")}"
    end

    # A covered action reads as its effective mode; an uncovered one says so,
    # and says whether that matters (a body-carrying verb with no contract is
    # unvalidated input, not just a gap in the table). A route to an action
    # the controller does not define says that instead of claiming a body.
    def status(entry)
      return [UNAUDITED_NOTES.fetch(entry.unaudited), ("ACCEPTS A BODY" if entry.body?)].compact.join(" — ") if entry.unaudited
      return ["no contract", uncovered_note(entry)].compact.join(" — ") unless entry.covered?

      parts = [entry.lazy? ? lazy_label(entry) : entry.mode.to_s]
      parts << "model: #{entry.model.name}" if entry.model.respond_to?(:name) && entry.model.name
      parts << "unknown: #{entry.unknown}" unless entry.unknown == :ignore
      parts << not_found_note(entry)
      parts.compact.join("  ")
    end

    # The note says what a lazy rule's row is worth; an action Rails would 404
    # has no check to describe.
    def lazy_label(entry)
      entry.missing_action? ? "lazy" : LAZY_NOTE
    end

    def uncovered_note(entry)
      not_found_note(entry) || inert_note(entry) || ("ACCEPTS A BODY" if entry.body?)
    end

    # Says why a declared contract is not counted, and keeps the body warning
    # a gate reader needs.
    def inert_note(entry)
      return unless entry.inert?

      [INERT_NOTES.fetch(entry.inert), ("ACCEPTS A BODY" if entry.body?)].compact.join(" — ")
    end

    # The one wording for a route Rails would 404, covered or not.
    def not_found_note(entry)
      "action not found" if entry.missing_action?
    end

    # The table lists rows (a verb on a path) and the summary counts routes;
    # when the two numbers differ, the line gives both and names each. Rows,
    # not distinct paths: PATCH and PUT on one path are two rows. It does not
    # say WHY they differ: an optional segment's variants are the usual
    # reason, but two concatenated route lists sharing a controller, action
    # and index collapse the same way.
    #
    # Each line agrees with its own count: "1 of those accepts", "1 covered
    # action declares ... for it". `rows` needs no singular — it only prints
    # when it exceeds the route count, so it is at least 2.
    def summary_lines(counts, rows: counts[:actions])
      body = counts[:uncovered_with_body]
      missing = counts[:missing_actions]
      models = counts[:unguarded_models]
      # Its own bucket, so the head line still adds up to the route count.
      not_found = ", #{missing} not found (Rails 404s #{missing == 1 ? 'it' : 'them'})" unless missing.zero?
      listed = " in #{rows} rows" unless rows == counts[:actions]
      [
        "",
        "#{counts[:actions]} routed action#{'s' unless counts[:actions] == 1}#{listed}: " \
        "#{counts[:enforced]} enforced, #{counts[:lazy]} lazy, #{counts[:monitored]} in monitor mode, " \
        "#{counts[:uncovered]} without a contract#{not_found}",
        "  #{body} of those accept#{'s' if body == 1} a request body" \
        "#{' — untrusted input reaches the action unchecked' unless body.zero?}",
        "  #{models} covered action#{models == 1 ? ' declares' : 's declare'} no model:, " \
        "so no schema-drift guard runs for #{models == 1 ? 'it' : 'them'}"
      ].join("\n")
    end

    def stale_lines(stale)
      pairs = stale.flat_map { |key, actions| actions.map { |action| "#{key}##{action}" } }
      "\nContracts declared for actions no route reaches or Rails would 404 (renamed or deleted?):\n" \
        "#{pairs.map { |pair| "  #{pair}" }.join("\n")}"
    end

    # One section per reason, in IGNORE_REASONS order, and one line per
    # controller#action with every verb it is routed on: a `via: :all`
    # catch-all is one line rather than five rows, so what was left out stays
    # visible without crowding the table it was left out of.
    def ignored_lines(ignored)
      IGNORE_REASONS.filter_map do |reason, heading|
        group = ignored.select { |entry| entry.ignored == reason }
        next if group.empty?

        verbs = group.group_by { |entry| "#{entry.controller}##{entry.action}" }
                     .transform_values { |list| list.map { |entry| entry.verb.to_s.upcase }.uniq.join(", ") }
        width = verbs.keys.map(&:length).max
        "\n#{heading}\n#{verbs.map { |pair, list| "  #{pair.ljust(width)}  #{list}" }.join("\n")}"
      end.join("\n")
    end

    def unmatched_lines(unmatched)
      "\nPermittable.audit_ignore entries that match no routed action (a typo, or a route since removed?):\n" \
        "#{unmatched.map { |item| "  #{item}" }.join("\n")}"
    end
  end
end
