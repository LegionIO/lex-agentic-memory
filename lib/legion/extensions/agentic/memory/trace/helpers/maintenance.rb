# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/local_persistence'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Maintenance never commits an ordinary caller's pending edits.
            # Each slice releases both the store mutex and the SQLite writer.
            module Maintenance
              def maintain_batch(traces:, **)
                @mutex.synchronize do
                  changes = {}
                  traces.each do |trace|
                    id = trace.fetch(:trace_id)
                    next unless @traces[id].equal?(trace)
                    next if @local_db && @dirty_trace_ids.include?(id)

                    delta = yield trace
                    changes[id] = delta if delta
                  end
                  next { updated: 0, removed: 0 } if changes.empty?

                  persist_maintenance!(changes: changes) if @local_db
                  apply_maintenance!(changes: changes)
                end
              end

              private

              def persist_maintenance!(changes:)
                db = Legion::Extensions::Agentic::Memory::Trace.local_database
                unless @local_db.equal?(db) && !db.in_transaction?
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                        'maintenance requires the original idle connection'
                end

                rows = @scope.rows(db: db)
                db.transaction(mode: :immediate) do
                  # Recheck ownership, reinforcement and deletion under write reservation.
                  filter_stale!(rows: rows, changes: changes)
                  expired = changes.select { |_, change| change == :prune }.keys
                  persist_deletes(db: db, rows: rows, trace_ids: expired, batch_size: changes.size) unless expired.empty?
                  updates = changes.except(*expired)
                  write_maintenance!(rows: rows, updates: updates) unless updates.empty?
                end
              end

              def filter_stale!(rows:, changes:)
                fields = %i[strength peak_strength emotional_intensity base_decay_rate reinforcement_count storage_tier]
                valid = {}
                # SQLite can resolve the partition and row IDs together. An
                # IN list of external trace IDs may scan the whole partition.
                ids = changes.keys.map { |id| @persisted_trace_rows.fetch(id).fetch(:id) }
                rows.where(id: ids).select(
                  :id, :trace_id, *fields, Sequel.cast(:last_reinforced, String).as(:reinforced),
                  Sequel.cast(:last_decayed, String).as(:decayed), Sequel.cast(:created_at, String).as(:created)
                ).each do |row|
                  id = row[:trace_id]
                  prior = @persisted_trace_rows[id]
                  next unless prior && prior[:id] == row[:id] && fields.all? { |field| prior[field] == row[field] }
                  next unless prior[:last_reinforced] == row[:reinforced] && prior[:last_decayed] == row[:decayed] && prior[:created_at] == row[:created]

                  valid[id] = true
                end
                changes.keep_if { |id, _| valid.key?(id) }
              end

              def write_maintenance!(rows:, updates:)
                # A sweep changes either tiers or decay fields, never payloads.
                updates = updates.transform_keys { |id| @persisted_trace_rows.fetch(id).fetch(:id) }
                values = if updates.values.first.key?(:storage_tier)
                           tiers = updates.transform_values { |change| change.fetch(:storage_tier).to_s }
                           { storage_tier: Sequel.case(tiers, Sequel[:storage_tier], Sequel[:id]) }
                         else
                           strengths = updates.transform_values { |change| change.fetch(:strength) }
                           { strength:     Sequel.case(strengths, Sequel[:strength], Sequel[:id]),
                             last_decayed: serialize_timestamp(updates.values.first.fetch(:last_decayed)) }
                         end
                return if rows.where(id: updates.keys).update(values) == updates.size

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'maintenance write not acknowledged'
              end

              def apply_maintenance!(changes:)
                expired = Set.new
                changes.each do |id, change|
                  if change == :prune
                    expired << id
                    @persisted_trace_rows.delete(id)
                    next
                  end

                  @traces[id] = @traces.fetch(id).merge(change)
                  next unless @local_db

                  row = @persisted_trace_rows.fetch(id)
                  if change.key?(:storage_tier)
                    row[:storage_tier] = change[:storage_tier].to_s
                  else
                    row[:strength] = change[:strength]
                    row[:last_decayed] = serialize_timestamp(change[:last_decayed])
                  end
                end
                remove_traces!(ids: expired) unless expired.empty?
                { updated: changes.size - expired.size, removed: expired.size }
              end
            end
          end
        end
      end
    end
  end
end
