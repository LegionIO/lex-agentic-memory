# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/storage'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            module ScopedAccess
              # The standalone trace client can be loaded before runner discovery.
              include Legion::Logging::Helper

              EMPTY_RESULT = { count: 0, traces: [].freeze }.freeze

              private

              def default_store
                @default_store || Legion::Extensions::Agentic::Memory::Trace.shared_store
              end

              def with_trace_store(agent_id:, identity:, store:, tags: [], selection: {}, write: false, failure: EMPTY_RESULT, &operation)
                tagged = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.private_tags?(tags: tags)
                return failure.merge(success: false, reason: :identity_required) if identity.nil? && tagged

                provided = store || @default_store
                unless Legion::Extensions::Agentic::Memory::Trace.current_binding?(store: provided)
                  return failure.merge(success: false, reason: :persistence_failed)
                end

                if identity.nil? && agent_id.nil?
                  public_store = store || default_store
                  return failure.merge(success: false, reason: :identity_required) if local_view?(store: public_store) && public_store.identity

                  return yield public_store
                end

                scope = Legion::Extensions::Agentic::Memory::Trace.local_scope(agent_id: agent_id, identity: identity)
                return failure.merge(success: false, reason: :invalid_scope) unless scope.valid?
                if (tagged && !scope.permits?(tags: tags)) || !store_matches?(store: provided, scope: scope)
                  return failure.merge(success: false, reason: :scope_mismatch)
                end

                local_trace_operation(scope: scope, selection: selection, write: write, failure: failure, &operation)
              rescue Sequel::Error, IOError, Legion::JSON::ParseError,
                     Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict => e
                handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                                 level: :warn, operation: :memory_trace_storage)
                failure.merge(success: false, reason: :persistence_failed)
              end

              def local_trace_operation(scope:, selection:, write:, failure:)
                db = Legion::Extensions::Agentic::Memory::Trace.local_database
                return failure.merge(success: false, reason: :local_store_unavailable) unless db

                # Each scoped operation sees current committed rows, including
                # another process's erasures. Never reuse a stale global cache.
                db.transaction(mode: write ? :immediate : :deferred) do
                  local = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(
                    partition_id: scope.agent_id, identity: scope.identity, selection: selection
                  )
                  result = yield local
                  if write && !local.flush
                    raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'local storage unavailable'
                  end

                  result.merge(success: result.fetch(:success, true))
                end
              end

              def store_matches?(store:, scope:)
                return true unless store

                local_view?(store: store) && store.partition_id == scope.agent_id && store.identity == scope.identity &&
                  Legion::Extensions::Agentic::Memory::Trace.current_binding?(store: store)
              end

              def local_view?(store:)
                store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
              end

              def visible_trace?(store:, trace:)
                return false unless trace
                return false if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.operational_trace?(trace: trace)
                return true if local_view?(store: store)

                !Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.private_tags?(tags: trace[:domain_tags])
              end

              def flush_public_store(store:, agent_id:, identity:)
                # Dream commits links and its page cursor together after
                # verifying the selected sources, not during an association walk.
                return if local_view?(store: store) && store.dream_window_current?

                store.flush if agent_id.nil? && identity.nil?
              end
            end
          end
        end
      end
    end
  end
end
