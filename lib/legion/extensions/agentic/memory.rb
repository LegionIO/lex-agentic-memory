# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require_relative 'memory/version'
require_relative 'memory/archaeology'
require_relative 'memory/paleontology'
require_relative 'memory/palimpsest'
require_relative 'memory/compression'
require_relative 'memory/hologram'
require_relative 'memory/offloading'
require_relative 'memory/nostalgia'
require_relative 'memory/echo'
require_relative 'memory/echo_chamber'
require_relative 'memory/immune_memory'
require_relative 'memory/reserve'
require_relative 'memory/consolidation'
require_relative 'memory/trace'
require_relative 'memory/episodic'
require_relative 'memory/semantic'
require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/extensions/agentic/memory/work_repository'
require_relative 'memory/semantic_priming'
require_relative 'memory/semantic_satiation'
require_relative 'memory/source_monitoring'
require_relative 'memory/transfer'
require_relative 'memory/communication_pattern'
require_relative 'memory/diary'

module Legion
  module Extensions
    module Agentic
      module Memory
        extend Legion::Extensions::Core if Legion::Extensions.const_defined? :Core, false

        def self.transport_required? = false
        def self.skills_required? = false
        def self.remote_invocable? = false
        def self.mcp_tools? = false
        def self.mcp_tools_deferred? = false
        def self.sticky_tools? = false

        def self.handle_pre_compact_event(event:, **)
          agent_id = event[:agent_id] || event[:agent]
          session = event[:session] || event[:transcript] || event[:messages]
          Legion::Extensions::Agentic::Memory::Consolidation::PreCompact.before_compact(session: session, agent_id: agent_id)
        end
      end
    end
  end
end

# LegionIO supplies the optional event bus. Standalone clients do not load it.
if defined?(Legion::Events)
  # Extension discovery runs before Core builds its settings. Merge into a
  # temporary copy so a late-loaded extension can bind an already running agent.
  config = Legion::Settings::DeepMerge.merge_defaults(
    defaults: Legion::Extensions::Agentic::Memory.default_settings, settings: Legion::Extensions::Agentic::Memory.settings
  )
  if config[:snapshot][:enabled]
    require 'legion/extensions/agentic/memory/trace/helpers/snapshot'

    Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot.register_hooks(events: Legion::Events)
  end

  if config[:pre_compact][:enabled]
    %w[chat.pre_compact context.pre_compact conversation.pre_compact].each do |event_name|
      Legion::Events.on(event_name) { |event| Legion::Extensions::Agentic::Memory.handle_pre_compact_event(event: event) }
    end
  end
end
