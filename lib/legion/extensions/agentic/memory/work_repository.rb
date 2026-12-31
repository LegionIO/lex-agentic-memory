# frozen_string_literal: true

require 'sequel'
require 'legion/extensions/agentic/memory/settings'
require 'legion/logging'
require 'legion/extensions/agentic/memory/trace/storage_error'

module Legion
  module Extensions
    module Agentic
      module Memory
        # In-process storage for one agent's private work. The including store
        # supplies the canonical @minds model class, @agent_key,
        # and a validated snapshot codec. Only scheduling fields leave the private envelope.
        module WorkRepository
          include Legion::Logging::Helper

          class InvalidSnapshot < IOError; end

          # Preparation and reservation each commit at most one owner. The
          # caller performs any external work after the reservation returns.
          def prepare_next(due_by: nil, exclude_owners: [], after_owner: nil, **, &)
            # One scheduler decision can include both queues. Skip occupied
            # owners before the scan budget and wrap once at the last owner.
            prepare_one(queue: due_by ? :due : :pending, due_by: due_by, exclude_owners: exclude_owners, after_owner: after_owner, &)
          end

          def reserve_work(now:, **, &)
            prepare_one(queue: :work_due, due_by: now, &)
          end

          def current_work?(owner:, generation:, **)
            row = work_row(owner: owner)
            return false unless row

            state = decode_snapshot(row: row)
            state[:generation] == generation && yield(state)
          end

          # Re-read the native revision before applying a result. The caller
          # verifies the current project, epoch, lease and step in its snapshot.
          def finish_work(owner:, generation:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            row = work_row(owner: owner)
            return unless row

            state = decode_snapshot(row: row)
            return unless state[:generation] == generation

            finished = yield state
            persist_state!(state: state, row: row, owner: row[:owner_key]) if finished
            log.debug do
              elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
              "[memory] operation=finish_work accepted=#{!finished.nil?} elapsed_ms=#{elapsed}"
            end
            finished
          end

          # Existing GAIA callers compose this genuine named-model query in
          # their own operation. It never selects or receives a database handle.
          def work_rows(**)
            @minds.on.where(agent_key: @agent_key, blocked: false)
          end

          private

          def work_row(owner:, **)
            @minds.on.where(agent_key: @agent_key, owner_key: owner, blocked: false).naked.first
          end

          def work_candidate(queue:, due_by:, exclude_owners:, after_owner:, **)
            eligible = case queue
                       when :pending then { pending: true }
                       when :due then Sequel.|({ pending: true }, Sequel[:work_due] <= due_by)
                       else Sequel[:work_due] <= due_by
                       end
            order = if after_owner
                      [Sequel.case({ (Sequel[:owner_key] > after_owner) => 0 }, 1), :owner_key]
                    elsif queue == :due
                      %i[updated_at revision owner_key]
                    else
                      [queue, :updated_at, :revision, :owner_key]
                    end
            @minds.on.where(agent_key: @agent_key, blocked: false).where(eligible)
                  .exclude(owner_key: exclude_owners).order(*order).naked.first
          end

          def prepare_one(queue:, due_by: nil, exclude_owners: [], after_owner: nil, **)
            policy = Legion::Extensions::Agentic::Memory.settings[:work_repository]
            Legion::Extensions::Agentic::Memory::Validation.work_repository!(work_repository: policy)

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            policy[:max_pending_scan].times do |attempt|
              row = work_candidate(queue: queue, due_by: due_by, exclude_owners: exclude_owners, after_owner: after_owner)
              unless row
                log.debug { "[memory] operation=prepare_work queue=#{queue} status=empty" }
                return nil
              end

              state = decode_snapshot(row: row)
              selected = yield state
              # A deferred attempt can advance its retry time without returning
              # a claim. The revision check covers the complete snapshot/index write.
              persist_state!(state: state, row: row, owner: row[:owner_key], skip_unchanged: selected.nil?)
              log.debug do
                elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                "[memory] operation=prepare_work queue=#{queue} attempts=#{attempt + 1} selected=#{!selected.nil?} elapsed_ms=#{elapsed}"
              end
              return selected
            rescue Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot => e
              raise unless row

              # Only suspend the observed corrupt revision. Concurrent
              # repairs, deletions, replay markers and the other queue survive.
              flags = { pending: false, work_due: nil }
              flags = flags.slice(queue) unless queue == :due
              eligible = case queue
                         when :pending then { pending: true }
                         when :due then Sequel.|({ pending: true }, Sequel[:work_due] <= due_by)
                         else Sequel[:work_due] <= due_by
                         end
              @minds.on.where(agent_key: @agent_key, blocked: false, owner_key: row[:owner_key], revision: row[:revision])
                    .where(eligible).exclude(owner_key: exclude_owners).update(flags)
              handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                               level: :warn, operation: 'gaia.mind.quarantine')
            end
            log.warn("[memory] operation=prepare_work queue=#{queue} status=deferred reason=scan_limit limit=#{policy[:max_pending_scan]}")
            nil
          end

          # Share the index projection with ordinary observations so a lease,
          # retry or withdrawal never diverges from its persisted snapshot.
          def persist_state!(state:, row:, owner:, skip_unchanged: false, **)
            snapshot = encode_snapshot(state: state, owner: owner)
            values = {
              snapshot: snapshot,
              pending:  state[:contexts].any? { |context| context[:pending] },
              work_due: state[:contexts].filter_map { |context| context[:work_due] }.min
            }
            return if skip_unchanged && row && values.all? { |key, value| row[key] == value }

            values[:updated_at] = Time.now.to_i
            return @minds.on.insert(values.merge(agent_key: @agent_key, owner_key: owner)) unless row

            wrote = @minds.on.where(agent_key: @agent_key, blocked: false, owner_key: owner, revision: row[:revision])
                          .update(values.merge(revision: row[:revision] + 1))
            raise IOError, 'concurrent GAIA state change' unless wrote == 1
          end
        end
      end
    end
  end
end
