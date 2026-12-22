# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/trace'
require 'legion/extensions/agentic/memory/trace/helpers/decay'
require 'legion/extensions/agentic/memory/trace/helpers/store'
require 'legion/extensions/agentic/memory/trace/runners/traces'
require 'legion/extensions/agentic/memory/trace/runners/consolidation'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          class Client
            include Legion::Extensions::Agentic::Memory::Trace::Runners::Traces
            include Legion::Extensions::Agentic::Memory::Trace::Runners::Consolidation

            def initialize(store: nil, **)
              @default_store = store
            end

            def store(**)
              default_store
            end
          end
        end
      end
    end
  end
end
