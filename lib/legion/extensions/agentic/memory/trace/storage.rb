# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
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
require 'legion/extensions/agentic/memory/trace/helpers/scheduled_maintenance'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          StoreBinding = ::Data.define(:version, :config, :store, :summary, :boot, :host_summary, :database, :serviced_at)
          private_constant :StoreBinding
          @binding = Concurrent::AtomicReference.new(StoreBinding.new(Object.new.freeze, nil, nil, nil, nil, nil, nil, nil))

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
              prior = @binding.get
              previous = prior.store
              if previous && prior.config == config && current_binding?(store: previous)
                log.debug { "[memory] operation=shared_store status=warm backend=#{previous.class.name}" }
                return previous
              end

              # Loading a local view or a cache index can be slow. Publish a
              # finished candidate once, preserving any concurrent winner.
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              log.debug { "[memory] operation=shared_store event=start status=#{previous ? :rebind : :cold} requested=#{config[:trace_store]}" }
              store = if previous && prior.config == config
                        reconnect_local_store(config: config, store: previous)
                      else
                        create_store(config: config)
                      end
              config = config.transform_values { |value| value.dup.freeze }.freeze
              if current_binding?(store: store)
                version = Object.new.freeze
                @binding.update do |active|
                  next active unless active.version.equal?(prior.version)

                  active.with(version: version, config: config, store: store, summary: nil, host_summary: nil, database: nil, serviced_at: nil)
                end
              end

              winner = @binding.get
              selected = winner.store
              if selected && winner.config == config && current_binding?(store: selected)
                log.info do
                  elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                  "[memory] operation=shared_store event=finish backend=#{selected.class.name} " \
                    "status=#{selected.equal?(store) ? :installed : :reused} elapsed_ms=#{elapsed}"
                end
                return selected
              end

              log.warn('[memory] operation=shared_store event=finish status=blocked reason=binding_changed')
              raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::WriteConflict, 'store binding changed during load'
            end

            def cached_store(**)
              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              current = @binding.get
              current.store if current.config == config && current_binding?(store: current.store)
            end

            # Scoped data is never delegated to the shared cache or SQL backend.
            def local_scope(agent_id:, identity:, **)
              Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(
                agent_id: agent_id.nil? ? Legion::Extensions::Agentic::Memory.settings[:agent_id] : agent_id, identity: identity
              )
            end

            # The host authorizes one local public partition. Never repoint the
            # configured store or retain a private identity in this binding.
            def bind_maintenance!(boot:, **)
              if Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.valid_host_boot?(boot: boot)
                config = Legion::Extensions::Agentic::Memory.settings.slice(:agent_id, :tenant_id, :trace_store)
                Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
                database = local_database if config[:trace_store].to_s == 'local' && ['default', boot[:agent_id]].include?(config[:agent_id].to_s)
                if database
                  current = { agent_id: boot[:agent_id].dup.freeze, generation: boot[:generation], database: database,
                              config: config.transform_values { |value| value.dup.freeze }.freeze }.freeze
                end
              end
              @binding.update do |prior|
                prior.boot == current ? prior : prior.with(boot: current, host_summary: nil)
              end
              log.debug { "[memory] operation=bind_maintenance requested=#{!boot.nil?} bound=#{!current.nil?}" }
              !current.nil?
            end

            # The host binding can be ready before the first maintenance page.
            # Return only its immutable public agent identifier.
            def bound_agent_id(**)
              boot = @binding.get.boot
              boot[:agent_id] if boot && current_maintenance_boot?(boot: boot)
            end

            # A cold timer must not hydrate the default store or its associations.
            def scheduled_maintenance(kind:, store: nil, **, &operation)
              return { deferred: true, reason: :shutting_down } if Legion::Settings[:client][:shutting_down]

              source = timer_source(store: store)
              return { deferred: true, reason: :storage_unavailable } unless source

              binding = @binding.get
              boot = binding.boot if !store && kind == :decay && source[:database] && binding.boot && current_maintenance?(boot: binding.boot, binding: binding)
              primary = source[:primary]
              current = ->(partition) { current_timer?(source: source, partition: partition, binding: binding, boot: boot) }
              policy = Legion::Extensions::Agentic::Memory.settings[:trace]
              Legion::Extensions::Agentic::Memory::Validation.trace!(trace: policy)
              schedule = Legion::Extensions::Agentic::Memory::Trace::Helpers::ScheduledMaintenance.new(
                source: source, kind: kind, host: boot&.fetch(:agent_id), limit: policy[:local_batch_size],
                current: current, last_run: binding.serviced_at
              )
              reports = schedule.run(&operation)
              publish_scheduled(reports: reports, primary: primary, boot: boot, binding: binding) if kind == :decay && !store

              reports[primary] || { deferred: true, reason: reports.empty? ? :interrupted : :batch_limit, more: true }
            end

            def scheduled_quota_store(**)
              source = timer_source(store: nil)
              return unless source
              return source[:store] if source[:store]

              store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(
                partition_id: source[:primary], selection: { trace_ids: [], quota_only: true }
              )
              store if store.bound_to?(database: source[:database])
            end

            # Use the same authoritative binding as scheduled maintenance. A
            # partial view must never replace a complete store or pending edits.
            def dream_store(previous:, resume:, history_limit: nil, **)
              return resume_dream_store(previous: previous) if resume

              config = Legion::Extensions::Agentic::Memory.settings
              return shared_store unless config[:trace_store].to_s == 'local' && local_data_connected?

              source = timer_source(store: nil)
              return unless source

              # A scheduled dream supplies a page limit. Keep its SQLite
              # snapshot and staged writes independent even after ordinary
              # recall has opened the full store.
              shared = source[:store]
              return shared if shared && (history_limit.nil? || !source[:database] || !shared.bound_to?(database: source[:database]))

              binding = @binding.get
              source[:config] = binding.config
              current = lambda do
                @binding.get.boot.equal?(binding.boot) &&
                  current_timer?(source: source, partition: source[:primary], binding: binding, boot: nil)
              end
              return unless current.call

              store = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(
                partition_id: source[:primary], selection: { dream: current, links: true, history_limit: history_limit, shared: shared }
              )
              store if store.bound_to?(database: source[:database]) && current.call
            end

            def last_maintenance_summary(agent_id: Legion::Extensions::Agentic::Memory.settings[:agent_id], generation: nil, **)
              current = @binding.get
              unless generation.nil?
                boot = current.boot
                return unless boot && boot[:agent_id] == agent_id && boot[:generation].equal?(generation)

                return current.host_summary if current_maintenance?(boot: boot, binding: current)

                return
              end

              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              return unless agent_id && agent_id.to_s == config[:agent_id].to_s

              return if current.database && (!local_data_connected? || !local_data_connection.equal?(current.database))

              current.summary if current.config == config && current_binding?(store: current.store)
            end

            def record_maintenance_summary(summary:, store: nil, **)
              memory = Legion::Extensions::Agentic::Memory.settings
              raise ArgumentError, 'memory settings must be a hash' unless memory.is_a?(Hash)

              config = memory.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              return unless store && current_binding?(store: store)

              receipt = summary.slice(:decayed, :pruned, :total, :remaining)
                               .merge(maintained_at: summary.fetch(:maintained_at).dup.freeze).freeze
              updated = @binding.update do |current|
                next current unless current.store.equal?(store) && current.config == config
                next current if current.summary && current.summary[:maintained_at] > receipt[:maintained_at]

                current.with(summary: receipt)
              end
              updated.summary if updated.summary.equal?(receipt)
            end

            def reset_store!(**)
              @binding.set(StoreBinding.new(Object.new.freeze, nil, nil, nil, nil, nil, nil, nil))
              nil
            end

            private

            def resume_dream_store(previous:)
              return previous if previous.equal?(cached_store)

              previous if previous.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store) && previous.dream_window_current?
            end

            def timer_source(store:)
              config = Legion::Extensions::Agentic::Memory.settings.slice(:agent_id, :tenant_id, :trace_store)
              Legion::Extensions::Agentic::Memory::Validation.storage!(**config)
              backend = store || cached_store
              case backend
              when Legion::Extensions::Agentic::Memory::Trace::Helpers::Store
                return if backend.identity || !current_binding?(store: backend)

                database = local_database
                # An early memory-only store can advance its own page without SQLite.
                return unless database || backend.bound_to?(database: nil)
              when nil
                if config[:trace_store].to_s == 'local' && local_data_connected?
                  # A failed probe must not hydrate the entire partition through shared_store.
                  database = local_database
                  return unless database && bind_cold_database?(database: database, config: config)
                else
                  # The legacy cache hydrates all keys at client startup.
                  return if !shared_sql_adapter? && cache_connected?

                  backend = shared_store
                end
              end

              { store: backend, database: database, primary: backend ? backend.partition_id : config[:agent_id].to_s,
                config: config, explicit: !store.nil? }
            end

            def bind_cold_database?(database:, config:)
              config = config.transform_values { |value| value.dup.freeze }.freeze
              current = @binding.get
              return true if !current.store && current.config == config && current.database.equal?(database)
              return false if current.store && current.config == config && (current_binding?(store: current.store) || current.store.pending_changes?)

              replacement = current.with(version: Object.new.freeze, config: config, store: nil, database: database, summary: nil,
                                         host_summary: nil, serviced_at: nil)
              @binding.compare_and_set(current, replacement)
            end

            def current_timer?(source:, partition:, binding:, boot:)
              return false if Legion::Settings[:client][:shutting_down]
              return false if source[:database] && (!local_data_connected? || !local_data_connection.equal?(source[:database]))
              return true if source[:explicit]

              current = @binding.get
              return false unless current.version.equal?(binding.version) && current.store.equal?(source[:store])
              return false unless Legion::Extensions::Agentic::Memory.settings.slice(:agent_id, :tenant_id, :trace_store) == source[:config]
              return true if partition == source[:primary]

              boot && current_maintenance?(boot: boot, binding: current)
            end

            def publish_scheduled(reports:, primary:, boot:, binding:)
              report = reports[primary]
              if report && report[:examined].positive?
                @binding.update do |current|
                  next current unless current.version.equal?(binding.version)

                  # A protected or deleted slot spends a turn but is not a measurement.
                  serviced = current.serviced_at && current.serviced_at >= report[:maintained_at] ? current.serviced_at : report[:maintained_at]
                  measured = report[:total].positive? && (!current.summary || current.summary[:maintained_at] < report[:maintained_at])
                  current.with(serviced_at: serviced, summary: measured ? report : current.summary)
                end
              end
              return unless boot

              measured = reports[boot[:agent_id]]
              return unless measured && measured[:total].positive?
              return unless measured[:total] == measured[:decayed] + measured[:pruned]

              record_host_summary(boot: boot, measured: measured)
            end

            def record_host_summary(boot:, measured:)
              observed = @binding.get
              return unless current_maintenance?(boot: boot, binding: observed)

              receipt = measured.slice(:decayed, :pruned, :total, :remaining, :examined, :more)
                                .merge(maintained_at: measured.fetch(:maintained_at).dup.freeze).freeze
              @binding.update do |latest|
                next latest unless latest.boot.equal?(boot) && latest.store.equal?(observed.store)
                next latest if latest.host_summary && latest.host_summary[:maintained_at] >= receipt[:maintained_at]

                latest.with(host_summary: receipt)
              end
            end

            def current_maintenance_boot?(boot:, **)
              return false if Legion::Settings[:client][:shutting_down]
              return false unless local_data_connected? && local_data_connection.equal?(boot[:database])
              return false unless Legion::Extensions::Agentic::Memory.settings.slice(:agent_id, :tenant_id, :trace_store) == boot[:config]

              @binding.get.boot.equal?(boot)
            end

            def current_maintenance?(boot:, binding: @binding.get)
              return false unless binding.boot.equal?(boot) && binding.config == boot[:config] && current_maintenance_boot?(boot: boot)
              return binding.database.equal?(boot[:database]) unless binding.store
              return false unless binding.store.is_a?(Legion::Extensions::Agentic::Memory::Trace::Helpers::Store)
              return false unless current_binding?(store: binding.store)

              # A separate default store can predate SQLite. Reusing the same
              # agent's pass requires that store to own the authorized handle.
              return false if boot[:agent_id] == binding.config[:agent_id].to_s && !binding.store.bound_to?(database: boot[:database])

              true
            end

            # A host reload replaces the SQLite handle even on the same path.
            # Reopen a clean view only. Never copy a cached row or a pending
            # write into a different connection, partition or fallback backend.
            def reconnect_local_store(config:, store:)
              database = local_database
              if database && !store.pending_changes?
                fresh = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(partition_id: config[:agent_id].to_s)
                return fresh if fresh.bound_to?(database: database) && current_binding?(store: fresh) && !store.pending_changes?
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
