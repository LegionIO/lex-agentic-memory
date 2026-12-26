# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/extensions/agentic/memory/trace/storage'
require 'legion/extensions/agentic/memory/trace/helpers/trace_receipt'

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
                return { success: false, reason: :invalid_scope } unless valid_contact_scope?(scope: scope, context_key: context_key, generation: generation)
                return { success: false, reason: :scope_mismatch } unless store_matches?(store: @default_store, scope: scope)

                limit = Legion::Extensions::Agentic::Memory.settings[:trace_query][:contact_sample_limit]
                Legion::Extensions::Agentic::Memory::Validation.contact_sample!(limit: limit)
                db = Legion::Extensions::Agentic::Memory::Trace.local_database
                return { success: false, reason: :local_store_unavailable } unless db

                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                samples = db.transaction do
                  scope.contact_samples(rows: scope.rows(db: db), context_key: context_key, generation: generation, limit: limit)
                end
                log.debug do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=contact_pattern scope=#{context_key == 'global' ? :global : :project} " \
                    "samples=#{samples.size} limit=#{limit} elapsed_ms=#{elapsed}"
                end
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

              def valid_contact_scope?(scope:, context_key:, generation:)
                receipt = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceReceipt
                scope.valid? && receipt.digest?(value: generation) && (context_key == 'global' || receipt.digest?(value: context_key))
              end
            end
          end
        end
      end
    end
  end
end
