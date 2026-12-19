# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Helpers
          # Compatibility with pre-0.2.4 top-level settings on standalone clients
          # and hosts without a migration. Only import the documented old keys.
          module LegacySettings
            def self.values(**)
              agent = Legion::Settings[:agent]
              data = Legion::Settings[:data]
              memory = Legion::Settings[:memory]
              snapshot = Legion::Settings[:snapshot]
              gaia = Legion::Settings[:gaia]
              defaults = {}
              defaults[:agent_id] = agent[:id] if agent.is_a?(Hash) && !agent[:id].nil?
              defaults[:tenant_id] = data[:tenant_id] if data.is_a?(Hash) && data.key?(:tenant_id)
              if memory.is_a?(Hash)
                defaults[:trace_store] = memory[:trace_store] if memory.key?(:trace_store)
                defaults[:pre_compact] = memory[:pre_compact].slice(:enabled) if memory[:pre_compact].is_a?(Hash)
              end
              defaults[:snapshot] = snapshot.slice(:enabled, :directory, :auto_restore_on_boot, :auto_save_on_shutdown) if snapshot.is_a?(Hash)
              if gaia.is_a?(Hash)
                defaults[:gaia] = gaia.slice(:enabled, :agent_id)
                defaults[:gaia][:learning] = gaia[:learning].slice(:enabled) if gaia[:learning].is_a?(Hash)
              end
              defaults
            end
          end
        end
      end
    end
  end
end
