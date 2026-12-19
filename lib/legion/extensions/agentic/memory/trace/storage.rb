# frozen_string_literal: true

require 'legion/extensions/agentic/memory/helpers/policy'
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
              config = Legion::Extensions::Agentic::Memory::Helpers::Policy.storage
              @store_lock.synchronize do
                if @store_config != config
                  @shared_store = create_store(config: config)
                  @store_config = config
                  @maintenance_summary = nil
                end
                @shared_store
              end
            end

            def cached_store(**)
              config = Legion::Extensions::Agentic::Memory::Helpers::Policy.storage
              @store_lock.synchronize { @shared_store if @store_config == config }
            end

            # Scoped data is never delegated to the shared cache or SQL backend.
            def local_scope(agent_id:, identity:, **)
              Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(
                agent_id: agent_id.nil? ? Legion::Extensions::Agentic::Memory::Helpers::Policy.storage[:agent_id] : agent_id, identity: identity
              )
            end

            def local_database(**)
              local_data_connection if local_store_available?
            end

            def last_maintenance_summary(**)
              @maintenance_summary if !@store_config || cached_store
            end

            def record_maintenance_summary(summary:, **)
              @maintenance_summary = summary
            end

            def reset_store!(**)
              @store_lock.synchronize do
                @store_config = nil
                @shared_store = nil
                @maintenance_summary = nil
              end
            end

            private

            def create_store(config:)
              if local_store_available? && config[:trace_store].to_sym != :shared
                log.debug '[memory] Using agent-local storage through Legion::Data::Local'
                Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: config[:agent_id])
              elsif postgres_available?
                log.debug '[memory] Using shared PostgresStore (write-through)'
                Legion::Extensions::Agentic::Memory::Trace::Helpers::PostgresStore.new(tenant_id: config[:tenant_id], agent_id: config[:agent_id])
              elsif cache_connected?
                log.debug '[memory] Using shared CacheStore (memcached)'
                Legion::Extensions::Agentic::Memory::Trace::Helpers::CacheStore.new(partition_id: config[:agent_id])
              else
                log.debug '[memory] Using agent-local in-memory Store'
                Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: config[:agent_id])
              end
            end

            def local_store_available?
              return false unless local_data_connected?

              db = local_data_connection
              db&.table_exists?(:memory_traces) && db.table_exists?(:memory_associations)
            rescue Sequel::Error, IOError => e
              handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                               level: :warn, operation: :memory_local_readiness)
              false
            end

            def postgres_available?
              db = data_connection
              db && %i[postgres mysql2].include?(db.adapter_scheme) &&
                db.table_exists?(:memory_traces) && db.table_exists?(:memory_associations) &&
                data_can_write?(:memory_traces) && data_can_write?(:memory_associations)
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
