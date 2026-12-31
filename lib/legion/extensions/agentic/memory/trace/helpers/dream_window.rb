# frozen_string_literal: true

require 'legion/extensions/agentic/memory/trace/helpers/maintenance_page'
require 'legion/extensions/agentic/memory/validation'

module Legion
  module Extensions
    module Agentic
      module Memory
        module Trace
          module Helpers
            # Local dreams read one rotating page plus a recent tail and nearby
            # associations. The partial view is never the shared trace store.
            module DreamWindow
              def dream_window_current?(**)
                @selection[:dream]&.call && Legion::Extensions::Agentic::Memory::Trace.current_binding?(store: self)
              end

              # Give the selector a fair starting point in the rotating page.
              # Recent and linked records must not advance this cursor.
              def dream_history_ids(**)
                return unless @selection[:dream]
                return [] unless @dream_page

                ensure_current_window!
                names = @view.get.rows.values.to_h { |row| [row[:id], row[:trace_id]] }
                @dream_page.ids.filter_map { |id| names[id]&.dup }
              end

              # Agenda history has its own chronological cursor in Imagination.
              # Load one page at a time without holding a checkout across a yield.
              def dream_agenda_traces(since:, newest: false, scopes: nil, **)
                return unless @selection[:dream]

                validate_agenda_query!(since: since, scopes: scopes)
                return [].lazy if @dream_high_water.nil? || scopes == []

                Enumerator.new do |output|
                  each_agenda_page(since: since, newest: newest, scopes: scopes) do |row|
                    trace = deserialize_trace_from_db(row)
                    payload = trace[:content_payload]
                    next unless payload.is_a?(Hash) && payload[:dream_agenda]
                    next unless trace[:domain_tags].include?("dream:#{payload[:dream_agenda]}")
                    next if trace[:domain_tags].include?('partner_interaction')

                    output << trace
                  end
                end.lazy
              end

              protected

              def pending_dream_source?(ids:, **)
                view = @view.get
                ids.any? { |id| view.deleted.include?(id) || view.dirty.include?(id) || view.removing?(id: id) }
              end

              # Only the window's own inserts and confirmed links become
              # visible here. Never flush or replace a foreground writer.
              def publish_dream!(snapshot:, changes:, counts:, policy:, **)
                @view.update do |current|
                  inserts = changes.reject do |id, _|
                    snapshot.rows.key?(id: id) || current.rows.key?(id: id) || current.traces.key?(id: id) || current.deleted.include?(id)
                  end
                  traces = current.traces.dup
                  inserts.each_key { |id| traces[id] = snapshot.traces.fetch(id: id) }
                  rows = current.rows.updated(entries: inserts)
                  associations = current.associations.dup
                  counts.each do |pair, count|
                    next unless pair.all? { |id| rows[id] && rows[id][:id] == snapshot.rows[id]&.fetch(:id) }

                    total = count + current.links.fetch(pair, 0)
                    next if associations.dig(*pair).to_i >= total

                    apply_link(traces: traces, associations: associations, pair: pair, count: total, policy: policy)
                  end
                  current.with(traces: traces, rows: rows, associations: associations)
                end
              end

              private

              def validate_agenda_query!(since:, scopes:)
                raise ArgumentError, 'since must be a Time or nil' unless since.nil? || since.is_a?(Time)
                return if scopes.nil? || (scopes.is_a?(Array) && scopes.all? { |id| id.nil? || (id.is_a?(String) && !id.empty?) })

                raise ArgumentError, 'scopes must contain only scope names or nil'
              end

              def prepare_dream_window
                raise ArgumentError, 'dream windows require a public partition' if @identity

                config = Legion::Extensions::Agentic::Memory.settings
                Legion::Extensions::Agentic::Memory::Validation.dream_window!(window: config[:dream_window])
                Legion::Extensions::Agentic::Memory::Validation.trace_query!(trace_query: config[:trace_query])
                limit = @selection[:history_limit]
                raise ArgumentError, 'history_limit must be a nonnegative integer' unless limit.nil? || (limit.is_a?(Integer) && limit >= 0)

                limits = config[:dream_window].merge(max_hops: config[:trace_query][:max_hops])
                limits[:history_limit] = [limits[:history_limit], limit].min if limit&.positive?
                @window_limits = limits.freeze
              end

              def dream_rows(rows:)
                @dream_page = Legion::Extensions::Agentic::Memory::Trace::Helpers::MaintenancePage.new(
                  database: @local_db, partition_id: @partition_id, kind: :dream, limit: @window_limits[:history_limit]
                )
                partition = Legion::Data::Model::Local::Memory::Trace.on(database: @local_db).where(partition_id: @partition_id)
                recent = partition.order(Sequel.desc(:id))
                @dream_high_water = recent.get(:id)
                tail = @window_limits[:recent_limit].positive? ? recent.limit(@window_limits[:recent_limit]).select_map(:id) : []
                ids = @dream_page.ids | tail
                log.debug { "[memory] operation=dream_window examined=#{ids.size} rotating=#{@dream_page.ids.size} more=#{@dream_page.more?}" }
                rows.where(id: ids)
              end

              def dream_inputs(rows:)
                rows.exclude(trace_type: %w[firmware identity]).exclude(storage_tier: 'erased')
                    .exclude(Sequel.lit(%q{instr(content, '"dream_agenda"') > 0}))
                    .where(Sequel.lit("NOT EXISTS (SELECT 1 FROM json_each(domain_tags) WHERE value LIKE 'dream:%' OR value = 'partner_interaction')"))
              end

              def load_dream_links(rows:, traces:, &read)
                remaining = @window_limits[:association_limit]
                frontier = traces.values
                seen = traces.keys.to_set
                model = Legion::Data::Model::Local::Memory::Trace.on(database: @local_db)
                @window_limits[:max_hops].times do
                  break if remaining.zero? || frontier.empty?

                  ids = frontier.flat_map { |trace| trace[:associated_traces] }.uniq.reject { |id| seen.include?(id) }.first(remaining)
                  break if ids.empty?

                  remaining -= ids.size
                  seen.merge(ids)
                  selected_rows(rows: rows.where(id: model.where(trace_id: ids).select(:id))).each(&read)
                  frontier = ids.filter_map { |id| traces[id] }
                end
              end

              def validate_dream_sources!(rows:, source_ids:)
                raise ArgumentError, 'source_ids must be an Array' unless source_ids.is_a?(Array)
                return if source_ids.empty?

                snapshot = @view.get
                fields = %i[id trace_id trace_type origin content domain_tags]
                expected = source_ids.uniq.to_h { |id| [id, snapshot.rows[id]&.slice(*fields)] }
                if expected.values.all? && !@selection[:shared]&.pending_dream_source?(ids: expected.keys)
                  actual = rows.exclude(storage_tier: 'erased').where(id: expected.values.map { |row| row[:id] })
                               .select(*fields).to_hash(:trace_id)
                  return if expected == actual
                end

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::StaleWindow, 'dream evidence changed'
              end

              def advance_dream_page!(db:, rows:, source_ids:, before_trace_id:)
                ensure_current_window!
                validate_dream_sources!(rows: rows, source_ids: source_ids)
                page = @dream_page
                return unless page

                if before_trace_id
                  before_id = @view.get.rows[before_trace_id]&.fetch(:id)
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::StaleWindow, 'unknown dream trace' unless before_id
                end
                unless page.advance!(before_id: before_id)
                  raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::StaleWindow, 'dream page changed'
                end

                db.after_commit(savepoint: true) { @dream_page = nil if @dream_page.equal?(page) }
              end

              def ensure_current_window!
                return if dream_window_current?

                raise Legion::Extensions::Agentic::Memory::Trace::Helpers::LocalPersistence::StaleWindow, 'dream partition changed'
              end

              def agenda_rows(scopes:)
                # Match the partial agenda index, including exact journal scope.
                # A plain rowid range makes SQLite scan the entire partition
                # instead of using the narrower scope index for old journals.
                rows = @scope.rows(db: @local_db).where(Sequel.cast(:id, Integer) <= @dream_high_water).exclude(storage_tier: 'erased')
                             .where(Sequel.lit(%q{trace_type = 'semantic' AND instr(content, '"dream_agenda"') > 0}))
                return rows unless scopes

                key = Sequel.lit("CASE WHEN json_valid(content) THEN json_extract(content, '$.dream_scope') END")
                return rows.where(key => nil) if scopes.compact.empty?

                matching = rows.where(key => scopes.compact.uniq)
                scopes.include?(nil) ? matching.union(rows.where(key => nil), all: true) : matching
              end

              def each_agenda_page(since:, newest:, scopes:, &)
                ensure_current_window!
                seconds, fraction = timestamp_order(db: @local_db, field: :created_at)
                stamp = (seconds * 1_000_000) + Sequel.function(:round, fraction * 1_000_000)
                rows = agenda_rows(scopes: scopes).select_append(stamp.as(:cursor_at)).order(:cursor_at, :id)
                rows = rows.where(stamp >= (since.to_i * 1_000_000) + since.usec) if since
                rows = rows.reverse if newest
                remaining = @dream_high_water
                size = @window_limits[:agenda_page_size]
                cursor = nil
                while remaining.positive?
                  ensure_current_window!
                  page = cursor ? rows.where(cursor) : rows
                  batch = page.limit(size).all
                  batch.each(&)
                  break if batch.size < size

                  remaining -= batch.size
                  at, id = batch.last.values_at(:cursor_at, :id)
                  later = newest ? stamp < at : stamp > at
                  tie = newest ? Sequel[:id] < id : Sequel[:id] > id
                  cursor = Sequel.|(later, Sequel.&({ stamp => at }, tie))
                end
              end
            end
          end
        end
      end
    end
  end
end
