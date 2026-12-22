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
          def prepare_next(**, &)
            prepare_one(eligible: work_rows.where(pending: true), queue: :pending, &)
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
            write_transaction(savepoint: true) do
              row = work_rows.where(owner_key: owner).first
              next unless row

              state = decode_snapshot(row: row)
              next unless state[:generation] == generation

              result = yield state
              persist_state!(state: state, row: row, owner: row[:owner_key]) if result
              result
            end
          end

          private

          def work_rows
            @minds.on(database: @db).where(agent_key: @agent_key, blocked: false)
          end

          def prepare_one(eligible:, queue:)
            policy = Legion::Extensions::Agentic::Memory.settings[:work_repository]
            Legion::Extensions::Agentic::Memory::Validation.work_repository!(work_repository: policy)
            return unless eligible.any?

            policy[:max_pending_scan].times do
              row = nil
              return write_transaction(savepoint: true) do
                row = eligible.order(queue, :updated_at, :revision, :owner_key).first
                next unless row

                state = decode_snapshot(row: row)
                result = yield state
                # A deferred attempt can advance its retry time without
                # returning a claim. Persist that change in the same transaction.
                persist_state!(state: state, row: row, owner: row[:owner_key])
                result
              end
            rescue Legion::Extensions::Agentic::Memory::WorkRepository::InvalidSnapshot => e
              raise unless row

              # Only suspend the corrupt revision after rollback. Concurrent
              # repairs, deletions, replay markers and the other queue survive.
              eligible.where(owner_key: row[:owner_key], revision: row[:revision])
                      .update(queue => (queue == :pending ? false : nil))
              handle_exception(Legion::Extensions::Agentic::Memory::Trace::StorageError.new(exception: e),
                               level: :warn, operation: 'gaia.mind.quarantine')
            end
            nil
          end

          # Share the index projection with ordinary observations so a lease,
          # retry or withdrawal never diverges from its persisted snapshot.
          def persist_state!(state:, row:, owner:)
            snapshot = encode_snapshot(state: state, owner: owner)
            values = {
              snapshot:   snapshot,
              pending:    state[:contexts].any? { |context| context[:pending] },
              work_due:   state[:contexts].filter_map { |context| context[:work_due] }.min,
              updated_at: Time.now.to_i
            }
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
