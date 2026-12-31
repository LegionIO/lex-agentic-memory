# frozen_string_literal: true

require 'concurrent/map'
require 'legion/extensions/agentic/memory/validation'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            module MaintenanceWindow
              # Each timer advances independently. The callback can edit the
              # store, fail, or finish after another pass has already moved on.
              module Slices
                def maintenance_slice(kind:, limit:, **)
                  raise ArgumentError, 'invalid maintenance kind' unless %i[decay tier].include?(kind)

                  Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: :local_batch_size)
                  cursors = @cursors
                  prior = cursors[kind]
                  traces, following, examined = maintenance_page(cursor: prior&.fetch(:cursor), limit: limit)
                  result = yield traces, more: !following.nil?, examined: examined
                  return result unless result
                  return result if result.is_a?(Hash) && (result[:success] == false || result[:deferred] || result[:error])

                  # Keep a distinct generation even when the position wraps to nil.
                  cursors.compute(kind) { |current| current.equal?(prior) ? { cursor: following }.freeze : current }
                  result
                end
              end

              include Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenanceWindow::Slices

              # SQLite supplies scoped physical IDs. A reused logical ID is
              # neither a match for the cached row nor a missing cache entry.
              def maintenance_records(rows:, **)
                view = @view.get
                pending = pending_trace_ids(view: view)
                records = []
                absent = []
                rows.each do |physical_id, trace_id|
                  next if pending.include?(trace_id)

                  record = view.traces[trace_id]
                  stored = view.rows[trace_id]
                  if record && stored && stored[:id] == physical_id
                    records << record
                  elsif !record && !stored
                    absent << physical_id
                  end
                end
                [records, absent]
              end

              private

              def maintenance_page(cursor:, limit:, **)
                @view.get.traces.maintenance_page(cursor: cursor, limit: limit)
              end
            end
          end
        end
      end
    end
  end
end
