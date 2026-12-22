# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/extensions/agentic/memory/trace/storage'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # In-process client only. The host authenticates the person and
            # authorizes the current project and generation before reading.
            module ContactPattern
              include Legion::Logging::Helper

              def contact_pattern(agent_id:, identity:, context_key:, generation:, **)
                return { success: false, reason: :invalid_scope } unless agent_id.is_a?(String) && identity.is_a?(String)

                scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: agent_id, identity: identity)
                unless scope.valid? && contact_digest?(generation) && (context_key == 'global' || contact_digest?(context_key))
                  return { success: false, reason: :invalid_scope }
                end
                return { success: false, reason: :scope_mismatch } unless store_matches?(store: @default_store, scope: scope)

                limit = Legion::Extensions::Agentic::Memory.settings[:trace_query][:contact_sample_limit]
                Legion::Extensions::Agentic::Memory::Validation.integer!(value: limit, name: 'trace_query.contact_sample_limit', range: 1..400)
                db = Legion::Extensions::Agentic::Memory::Trace.local_database
                return { success: false, reason: :local_store_unavailable } unless db

                samples = contact_samples(db: db, scope: scope, context_key: context_key, generation: generation, limit: limit)
                latest = samples.last
                key = [scope.agent_id, scope.identity, context_key, generation, latest[:event_id]] if latest
                {
                  success:         true,
                  sample_count:    samples.size,
                  last_contact_at: latest&.fetch(:created_at)&.getutc,
                  last_event_id:   latest&.fetch(:event_id),
                  contact_id:      key && Digest::SHA256.hexdigest(Legion::JSON.dump(key)),
                  intervals:       samples.each_cons(2).map { |a, b| b[:created_at] - a[:created_at] }
                }
              rescue Sequel::Error, IOError, SystemCallError => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_contact_pattern)
                { success: false, reason: :persistence_failed }
              end

              private

              def contact_digest?(value)
                value.is_a?(String) && value.ascii_only? && value.match?(/\A[0-9a-f]{64}\z/)
              end

              def contact_samples(db:, scope:, context_key:, generation:, limit:)
                # Use only the scalar contact fields. A replay cannot move
                # the first occurrence forward or crowd out another event.
                payload = Sequel.lit('CASE WHEN json_valid(content) THEN content END')
                event = Sequel.function(:json_extract, payload, '$.event_id')
                rows = scope.rows(db: db).where(trace_type: 'episodic', origin: 'direct_experience').exclude(storage_tier: 'erased')
                rows = rows.where(Sequel.lit("EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value = 'partner_interaction')"))
                           .where(Sequel.lit('EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value = ?)', "partner:#{scope.identity}"))
                           .where(Sequel.function(:json_extract, payload, '$.identity')    => scope.identity,
                                  Sequel.function(:json_extract, payload, '$.context_key') => context_key,
                                  Sequel.function(:json_extract, payload, '$.generation')  => generation,
                                  Sequel.function(:length, event)                          => 64)
                first_ids = rows.group(event).select(Sequel.function(:min, :id))
                rows.where(id: first_ids)
                    .select(:created_at, event.as(:event_id), Sequel.function(:json_extract, payload, '$.conversation_id').as(:conversation_id),
                            Sequel.function(:json_extract, payload, '$.exchange_id').as(:exchange_id))
                    .order(Sequel.desc(:created_at), Sequel.desc(:id)).limit(limit).all.reverse.select { |row| bound_contact?(row) }
              end

              def bound_contact?(row)
                ids = row.values_at(:conversation_id, :exchange_id)
                unless ids.all? { |id| id.is_a?(String) && Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_identifier?(value: id) }
                  return false
                end

                row[:event_id] == Digest::SHA256.hexdigest(Legion::JSON.dump(['input', *ids]))
              end
            end
          end
        end
      end
    end
  end
end
