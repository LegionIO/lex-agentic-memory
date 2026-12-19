# frozen_string_literal: true

require 'legion/settings'
require 'legion/settings/deep_merge'

module Legion
  module Extensions
    module Agentic
      module Memory
        extend Legion::Settings::Helper

        def self.default_settings(**)
          {
            agent_id:    'default',
            tenant_id:   nil,
            trace_store: :local,
            pre_compact: { enabled: true },
            snapshot:    {
              enabled:               false,
              directory:             '~/.legionio/snapshots',
              auto_restore_on_boot:  true,
              auto_save_on_shutdown: true
            }
          }
        end
      end
    end
  end
end
