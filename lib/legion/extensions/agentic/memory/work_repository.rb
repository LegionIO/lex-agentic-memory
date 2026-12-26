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
        # supplies @db, the canonical @minds model class, @agent_key,
        # an immediate write_transaction and a validated snapshot codec. Only scheduling fields leave the private envelope.
        module WorkRepository
          include Legion::Logging::Helper

          class InvalidSnapshot < IOError; end

          # Preparation and reservation each commit at most one owner. The
          # caller performs any external work after the reservation returns.
          def prepare_next(due_by: nil, exclude_owners: [], after_owner: nil, **, &)
            rows = work_rows
            rows = rows.exclude(owner_key: exclude_owners) unless exclude_owners.empty?
            return prepare_one(eligible: rows.where(pending: true), queue: :pending, after_owner: after_owner, &) unless due_by

            # One scheduler decision can include both queues. Skip occupied
            # owners before the scan budget and wrap once at the last owner.
            eligible = rows.where(Sequel.|({ pending: true }, Sequel[:work_due] <= due_by))
            prepare_one(eligible: eligible, queue: :due, after_owner: after_owner, &)
          end

          def reserve_work(now:, **, &)
            prepare_one(eligible: work_rows.where(Sequel[:work_due] <= now), queue: :work_due, &)
          end

          def current_work?(owner:, generation:, **)
            row = work_rows.where(owner_key: owner).first
            return false unless row

            state = decode_snapshot(row: row)
            state[:generation] == generation && yield(state)
          end

          # Re-read inside the writer transaction. The caller verifies the
          # current project, epoch, lease and step before returning a result.
          def finish_work(owner:, generation:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            finished = write_transaction(savepoint: true) do
              row = work_rows.where(owner_key: owner).first
              next unless row

              state = decode_snapshot(row: row)
              next unless state[:generation] == generation

              result = yield state
              persist_state!(state: state, row: row, owner: row[:owner_key]) if result
              result
            end
            log.debug do
              elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
              "[memory] operation=finish_work accepted=#{!finished.nil?} elapsed_ms=#{elapsed}"
            end
            finished
          end

          private

          def work_rows
            @minds.on(database: @db).where(agent_key: @agent_key, blocked: false)
          end

          def prepare_one(eligible:, queue:, after_owner: nil)
            policy = Legion::Extensions::Agentic::Memory.settings[:work_repository]
            Legion::Extensions::Agentic::Memory::Validation.work_repository!(work_repository: policy)
            unless eligible.any?
              log.debug { "[memory] operation=prepare_work queue=#{queue} status=empty" }
              return
            end

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            ordered = if after_owner
                        eligible.order(Sequel.case({ (Sequel[:owner_key] > after_owner) => 0 }, 1), :owner_key)
                      elsif queue == :due
                        eligible.order(:updated_at, :revision, :owner_key)
                      else
                        eligible.order(queue, :updated_at, :revision, :owner_key)
                      end
            policy[:max_pending_scan].times do |attempt|
              row = nil
              selected = write_transaction(savepoint: true) do
                row = ordered.first
                next unless row

                state = decode_snapshot(row: row)
                result = yield state
                # A deferred attempt can advance its retry time without
                # returning a claim. Persist that change in the same transaction.
                persist_state!(state: state, row: row, owner: row[:owner_key], skip_unchanged: result.nil?)
                result
              end
              log.debug do
                elapsed = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(3)
                "[memory] operation=prepare_work queue=#{queue} attempts=#{attempt + 1} selected=#{!selected.nil?} elapsed_ms=#{elapsed}"
              end
              return selected
            rescue Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot => e
              raise unless row

              # Only suspend the corrupt revision after rollback. Concurrent
              # repairs, deletions, replay markers and the other queue survive.
              flags = { pending: false, work_due: nil }
              flags = flags.slice(queue) unless queue == :due
              eligible.where(owner_key: row[:owner_key], revision: row[:revision]).update(flags)
              handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                               level: :warn, operation: 'gaia.mind.quarantine')
            end
            log.warn("[memory] operation=prepare_work queue=#{queue} status=deferred reason=scan_limit limit=#{policy[:max_pending_scan]}")
            nil
          end

          # Share the index projection with ordinary observations so a lease,
          # retry or withdrawal never diverges from its persisted snapshot.
          def persist_state!(state:, row:, owner:, skip_unchanged: false)
            snapshot = encode_snapshot(state: state, owner: owner)
            values = {
              snapshot: snapshot,
              pending:  state[:contexts].any? { |context| context[:pending] },
              work_due: state[:contexts].filter_map { |context| context[:work_due] }.min
            }
            return if skip_unchanged && row && values.all? { |key, value| row[key] == value }

            values[:updated_at] = Time.now.to_i
            return @minds.on(database: @db).insert(values.merge(agent_key: @agent_key, owner_key: owner)) unless row

            current = work_rows.where(owner_key: owner, revision: row[:revision])
            wrote = current.update(values.merge(revision: row[:revision] + 1))
            raise IOError, 'concurrent GAIA state change' unless wrote == 1
          end
        end
      end
    end
  end
end
