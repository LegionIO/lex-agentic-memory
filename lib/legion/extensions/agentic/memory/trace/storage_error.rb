# frozen_string_literal: true

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          # A database or parser error may retain the full statement or document.
          # Preserve the class and stack locations without passing it to the event bus.
          class StorageError < StandardError
            def initialize(exception:, **)
              super("Memory storage failed (#{exception.class.name})")
              locations = exception.backtrace_locations
              locations = caller_locations(1, 32) if locations.nil? || locations.empty?
              frames = locations.first(32).filter_map do |location|
                path = location.absolute_path&.match(%r{/lib/(legion(?:/[a-z0-9_/-]+)?\.rb)\z})
                "#{path[1]}:#{location.lineno}" if path
              end
              set_backtrace(frames)
            end
          end
        end
      end
    end
  end
end
