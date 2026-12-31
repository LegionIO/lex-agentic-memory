# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/trace'
require 'legion/extensions/agentic/memory/trace/helpers/decay'
require 'legion/extensions/agentic/memory/trace/helpers/store'
require 'legion/extensions/agentic/memory/trace/helpers/contact_pattern'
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
            include Legion::Extensions::Agentic::Memory::Trace::Helpers::ContactPattern

            def initialize(store: nil, **)
              @default_store = store
            end

            def store(window: nil, resume: false, history_limit: nil, **)
              return default_store unless window == :dream && !@default_store

              @dream_store = Legion::Extensions::Agentic::Memory::Trace.dream_store(previous: @dream_store, resume: resume, history_limit: history_limit)
            end
          end
        end
      end
    end
  end
end
