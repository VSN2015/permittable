require "action_dispatch"

# Rails main removed dynamic `:action` and `:controller` segments: drawing one
# raises ArgumentError. Older Rails still routes them (with a deprecation
# warning), so the specs that draw one run only where it can be drawn.
module DynamicSegments
  # Asked once, by drawing a throwaway route.
  SUPPORTED = begin
    ActionDispatch::Routing::RouteSet.new.draw { post "probe/:action", controller: "probe" }
    true
  rescue ArgumentError
    false
  end

  SKIP_MESSAGE = "this Rails removed dynamic :action/:controller segments".freeze
end

RSpec.configure do |config|
  # `:dynamic_segments` examples are skipped where Rails cannot draw them.
  config.before(:each, :dynamic_segments) { skip DynamicSegments::SKIP_MESSAGE unless DynamicSegments::SUPPORTED }
end
