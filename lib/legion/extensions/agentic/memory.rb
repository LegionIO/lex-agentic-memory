# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/version'
require 'legion/extensions/agentic/memory/archaeology'
require 'legion/extensions/agentic/memory/paleontology'
require 'legion/extensions/agentic/memory/palimpsest'
require 'legion/extensions/agentic/memory/compression'
require 'legion/extensions/agentic/memory/hologram'
require 'legion/extensions/agentic/memory/offloading'
require 'legion/extensions/agentic/memory/nostalgia'
require 'legion/extensions/agentic/memory/echo'
require 'legion/extensions/agentic/memory/echo_chamber'
require 'legion/extensions/agentic/memory/immune_memory'
require 'legion/extensions/agentic/memory/reserve'
require 'legion/extensions/agentic/memory/consolidation'
require 'legion/extensions/agentic/memory/trace'
require 'legion/extensions/agentic/memory/episodic'
require 'legion/extensions/agentic/memory/semantic'
require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/extensions/agentic/memory/work_repository'
require 'legion/extensions/agentic/memory/semantic_priming'
require 'legion/extensions/agentic/memory/semantic_satiation'
require 'legion/extensions/agentic/memory/source_monitoring'
require 'legion/extensions/agentic/memory/transfer'
require 'legion/extensions/agentic/memory/communication_pattern'
require 'legion/extensions/agentic/memory/diary'

module Legion
  module Extensions
    module Agentic
      module Memory
        extend Legion::Extensions::Core if Legion::Extensions.const_defined? :Core, false

        def self.transport_required?(**) = false
        def self.skills_required?(**) = false
        def self.remote_invocable?(**) = false
        def self.mcp_tools?(**) = false
        def self.mcp_tools_deferred?(**) = false
        def self.sticky_tools?(**) = false

        def self.handle_pre_compact_event(event:, **)
          return unless settings[:pre_compact][:enabled] == true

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
  config = Legion::Extensions::Agentic::Memory.settings
  Legion::Extensions::Agentic::Memory::Validation.lifecycle!(snapshot: config[:snapshot], pre_compact: config[:pre_compact])
  require 'legion/extensions/agentic/memory/trace/helpers/snapshot'

  # Ruby loads the extension once. A later service reload can enable snapshots.
  Legion::Extensions::Agentic::Memory::Trace::Helpers::Snapshot.register_hooks(events: Legion::Events)

  if config[:pre_compact][:enabled]
    %w[chat.pre_compact context.pre_compact conversation.pre_compact].each do |event_name|
      Legion::Events.on(event_name) { |event| Legion::Extensions::Agentic::Memory.handle_pre_compact_event(event: event) }
    end
  end
end
