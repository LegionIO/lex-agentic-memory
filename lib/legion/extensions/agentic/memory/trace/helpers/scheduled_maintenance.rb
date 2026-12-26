# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/maintenance_page'
require 'legion/extensions/agentic/memory/trace/helpers/trace_scope'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # The configured partition shares one allowance with the optional
            # host partition. Private rows cost a slot but never supply content.
            class ScheduledMaintenance
              include Legion::Logging::Helper

              def initialize(kind:, source:, host:, limit:, current:, last_run: nil, **)
                @kind = kind
                @store = source[:store]
                @database = source[:database]
                @primary = source.fetch(:primary)
                @host = host
                @limit = limit
                @current = current
                @last_run = last_run
              end

              def run(**, &)
                started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                remaining = @limit
                reports = {}
                progress = { examined: 0, selected: 0 }
                reason = nil
                partitions.each do |partition|
                  unless remaining.positive?
                    reason = :batch_limit
                    break
                  end

                  unless @current.call(partition)
                    reason = :inactive_binding
                    break
                  end

                  report = if local?(partition)
                             local_page(partition: partition, limit: remaining, progress: progress, &)
                           else
                             store_page(limit: remaining, progress: progress, &)
                           end
                  unless report && !report[:deferred] && @current.call(partition)
                    reason = report&.fetch(:reason, nil) || :interrupted
                    break
                  end

                  remaining -= report.fetch(:examined)
                  reports[partition] = report.freeze
                end
                # The primary return value may omit work on the host partition.
                # Report this wake once, after both partitions exit their writers.
                elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                status, reason = wake_status(reports: reports, reason: reason)
                outcome = wake_summary(reports: reports, progress: progress, status: status, reason: reason, elapsed: elapsed)
                if status == :deferred
                  log.warn(outcome)
                elsif progress[:examined].positive? || reason
                  log.info(outcome)
                else
                  log.debug(outcome)
                end
                reports
              end

              private

              def wake_status(reports:, reason:)
                return [:deferred, reason] if reason && reason != :batch_limit
                return %i[pending batch_limit] if reason == :batch_limit || reports.values.any? { |row| row[:more] }

                [:complete, nil]
              end

              def wake_summary(reports:, progress:, status:, reason:, elapsed:)
                rows = reports.values
                decayed = rows.sum { |row| row.fetch(:decayed, 0) }
                migrated = rows.sum { |row| row.fetch(:migrated, 0) }
                pruned = rows.sum { |row| row.fetch(:pruned, 0) }
                source = @store ? @store.class.name : 'sqlite'
                retained = @kind == :tier && rows.any? ? progress[:selected] : rows.sum { |row| row.fetch(:remaining, 0) }
                "[memory] event=finish scheduled=true operation=#{@kind} status=#{status} reason=#{reason || :none} " \
                  "backend=#{source} warm=#{!@store.nil?} primary=#{reports.key?(@primary)} host=#{reports.key?(@host)} limit=#{@limit} " \
                  "examined=#{progress[:examined]} selected=#{progress[:selected]} updated=#{decayed + migrated} " \
                  "decayed=#{decayed} pruned=#{pruned} retained=#{retained} migrated=#{migrated} " \
                  "page_slots_left=#{@limit - progress[:examined]} more=#{status != :complete} elapsed_ms=#{elapsed}"
              end

              def local?(partition)
                @database && (partition != @primary || !@store || @store.bound_to?(database: @database))
              end

              # Even a one-row allowance gives each occupied partition a turn.
              def partitions
                return [@primary] unless @host && @host != @primary

                [@primary, @host].sort_by do |partition|
                  if local?(partition)
                    Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenancePage.last_advance(
                      database: @database, partition_id: partition, kind: @kind
                    )
                  else
                    @last_run ? (@last_run.to_r * 1_000_000).to_i : 0
                  end
                end
              end

              def store_page(limit:, progress:)
                @store.maintenance_slice(kind: @kind, limit: limit) do |traces, more:, examined:|
                  progress[:examined] += examined
                  next unless @current.call(@primary)

                  batch = traces.reject { |trace| trace[:unresolved] || trace[:trace_type].to_s == 'firmware' }
                  progress[:selected] += batch.size
                  counts = @store.maintain_batch(traces: batch) { |trace| yield(trace, true) }
                  next counts if counts[:deferred]

                  report(counts: counts, selected: batch.size, scanned: examined, more: more)
                end
              end

              def local_page(partition:, limit:, progress:, &operation)
                page = Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenancePage.new(
                  database: @database, partition_id: partition, kind: @kind, limit: limit
                )
                progress[:examined] += page.ids.size
                checkpoint = -> { @current.call(partition) && page.advance! }
                batches = selected_batches(partition: partition, ids: page.ids)
                selected = batches.sum { |_, records| records.size }
                progress[:selected] += selected
                return unless @current.call(partition)

                counts = apply_batches(batches: batches, partition: partition, checkpoint: checkpoint, &operation)
                return unless counts

                report(counts: counts, selected: selected, scanned: page.ids.size, more: page.more?)
              end

              def apply_batches(batches:, partition:, checkpoint:)
                # Compute both views before reserving the writer. Every staged
                # view and the cursor share this transaction's commit or rollback.
                writes = []
                batches.each do |store, rows|
                  return nil unless @current.call(partition)

                  store.maintain_batch(traces: rows, page_writes: writes) { |trace| yield(trace, partition == @primary) }
                end
                @database.transaction(mode: :immediate) do
                  updated = removed = 0
                  writes.each do |write|
                    counts = write.call
                    updated += counts[:updated]
                    removed += counts[:removed]
                  end
                  raise Sequel::Rollback unless checkpoint.call

                  { updated: updated, removed: removed }
                end
              end

              # Use the original records for cached IDs to detect concurrent edits.
              # Never install a page as the application's shared store.
              def selected_batches(partition:, ids:)
                return [] if ids.empty?

                batches = []
                if partition == @primary && @store
                  scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: partition)
                  rows = scope.rows(db: @database).where(id: ids, unresolved: false).exclude(trace_type: 'firmware')
                  records, ids = @store.maintenance_records(rows: rows.select_map(%i[id trace_id]))
                  batches << [@store, records] if records.any?
                end
                return batches if ids.empty?

                view = Legion::Extensions::Agentic::Memory::Trace::Helpers::Store.new(
                  partition_id: partition, selection: { maintenance_ids: ids, public_decay: partition != @primary }
                )
                raise IOError, 'memory maintenance connection changed' unless view.bound_to?(database: @database)

                batches << [view, view.traces.values]
              end

              def report(counts:, selected:, scanned:, more:)
                position = { examined: scanned, more: more, maintained_at: Time.now.utc.freeze }
                return position.merge(migrated: counts.fetch(:updated)) if @kind == :tier

                position.merge(decayed: counts.fetch(:updated), pruned: counts.fetch(:removed),
                               total: selected, remaining: selected - counts.fetch(:removed))
              end
            end
          end
        end
      end
    end
  end
end
