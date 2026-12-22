# frozen_string_literal: true

require 'legion/extensions/agentic/memory/settings'
require 'legion/logging'
require 'legion/cache'
require 'legion/data'
require 'legion/extensions/agentic/memory/trace/storage_error'
require 'legion/extensions/agentic/memory/trace/version'
require 'legion/extensions/agentic/memory/trace/helpers/trace'
require 'legion/extensions/agentic/memory/trace/helpers/decay'
require 'legion/extensions/agentic/memory/trace/helpers/store'
require 'legion/extensions/agentic/memory/trace/helpers/cache_store'
require 'legion/extensions/agentic/memory/trace/helpers/postgres_store'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          @store_lock = Mutex.new

          class << self
            include Legion::Logging::Helper
            include Legion::Cache::Helper
            include Legion::Data::Helper

            # Process-wide default trace store. All memory runners delegate here so
            # traces written by one component remain visible to the rest of the
            # current agent runtime. Raw trace storage prefers agent-local durable
            # state and only falls back to shared stores when explicitly requested
            # or when local persistence is unavailable.
            def shared_store(**)
              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              @store_lock.synchronize do
                if @store_config != config
                  @shared_store = create_store(config: config)
                  @store_config = config.transform_values(&:dup).freeze
                  @maintenance_summary = nil
                elsif !current_binding?(store: @shared_store)
                  @maintenance_summary = nil
                  @shared_store = reconnect_local_store(config: config)
                end
                @shared_store
              end
            end

            def cached_store(**)
              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              @store_lock.synchronize { @shared_store if @store_config == config && current_binding?(store: @shared_store) }
            end

            def current_binding?(store:, **)
              return true unless store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
              return true if store.bound_to?(database: nil)

              local_data_connected? && store.bound_to?(database: local_data_connection)
            end

            # Scoped data is never delegated to the shared cache or SQL backend.
            def local_scope(agent_id:, identity:, **)
              Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(
                agent_id: agent_id.nil? ? Legion::Extensions::Agentic::Memory.settings[:agent_id] : agent_id, identity: identity
              )
            end

            def last_maintenance_summary(agent_id: Legion::Extensions::Agentic::Memory.settings[:agent_id], **)
              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              return unless agent_id && agent_id.to_s == config[:agent_id].to_s

              @store_lock.synchronize { @maintenance_summary if @store_config == config && current_binding?(store: @shared_store) }
            end

            def record_maintenance_summary(summary:, store: nil, **)
              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              @store_lock.synchronize do
                next unless store && @shared_store.equal?(store) && @store_config == config && current_binding?(store: store)
                next if @maintenance_summary && @maintenance_summary[:maintained_at] > summary[:maintained_at]

                @maintenance_summary = summary.slice(:decayed, :pruned, :total, :remaining)
                                              .merge(maintained_at: summary.fetch(:maintained_at).dup.freeze).freeze
              end
            end

            def reset_store!(**)
              @store_lock.synchronize do
                @store_config = nil
                @shared_store = nil
                @maintenance_summary = nil
              end
            end

            private

            # A host reload replaces the SQLite handle even on the same path.
            # Reopen a clean view only. Never copy a cached row or a pending
            # write into a different connection, partition or fallback backend.
            def reconnect_local_store(config:)
              database = local_database
              if database && !@shared_store.pending_changes?
                fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: config[:agent_id].to_s)
                return fresh if fresh.bound_to?(database: database) && current_binding?(store: fresh) && !@shared_store.pending_changes?
              end

              raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict,
                    'local store cannot be rebound'
            end

            def create_store(config:)
              if config[:trace_store].to_sym != :shared && local_database
                log.debug '[memory] Using agent-local storage through Legion::Data::Local'
                return Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: config[:agent_id].to_s)
              end

              if shared_sql_adapter?
                store = Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore.new(tenant_id: config[:tenant_id], agent_id: config[:agent_id])
                if store.db_ready?
                  log.debug '[memory] Using shared PostgresStore (write-through)'
                  return store
                end
              end

              if cache_connected?
                log.debug '[memory] Using shared CacheStore (memcached)'
                Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore.new(partition_id: config[:agent_id].to_s)
              else
                log.debug '[memory] Using agent-local in-memory Store'
                Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: config[:agent_id].to_s)
              end
            end

            def shared_sql_adapter?
              %i[postgres mysql2].include?(data_connection&.adapter_scheme)
            rescue Sequel::Error, IOError => e
              handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                               level: :warn, operation: :memory_shared_readiness)
              false
            end
          end
        end
      end
    end

    Legion::Data::Local.register_migrations(
      name: :memory,
      path: File.join(__dir__, 'local_migrations')
    )
  end
end
