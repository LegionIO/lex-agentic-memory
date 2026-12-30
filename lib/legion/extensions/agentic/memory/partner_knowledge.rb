# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge/schema'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/agentic/memory/partner_knowledge/reducer'
require 'legion/extensions/agentic/memory/partner_knowledge/selection'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Agentic
      module Memory
        # The caller owns the transaction, authentication and durable replay
        # index. This reducer only processes bounded structured observations.
        class PartnerKnowledge
          class InvalidState < IOError; end

          class << self
            include Legion::Logging::Helper
            include Legion::Extensions::Agentic::Memory::PartnerKnowledge::Schema
            include Legion::Extensions::Agentic::Memory::PartnerKnowledge::Reducer
            include Legion::Extensions::Agentic::Memory::PartnerKnowledge::Selection

            def valid?(state:, scope:, **)
              valid_snapshot?(state, scope)
            end

            def valid_value?(value:, **)
              label?(value, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_VALUE_BYTES)
            end

            # Preserve the public keywords and keep trusted provenance explicit.
            def observe(state:, turn:, evidence_id:, conversation:, scope:, held_ids: [], schema: nil, basis: nil, occurred_at: nil, speaker: nil, **) # rubocop:disable Metrics/ParameterLists
              draft = working_copy(state, scope, schema: schema)
              unchanged = nil
              observed = reduce(
                draft, turn, evidence_id, conversation, held_ids: held_ids,
                basis: basis, occurred_at: occurred_at, speaker: speaker
              ) do |id, policy|
                next unless block_given? && turn[:concepts].size == 1

                unchanged = id if review_entries(draft, policy: policy)[:facts].any? { |fact| fact[:id] == id }
              end
              result = copy(observed)
              # A mention can add an episode. No other fact may change or expire.
              yield unchanged_work_id: unchanged.dup.freeze if unchanged && state[:entries] == result[:entries]
              log.debug { "[memory] operation=partner_observe entries=#{result[:entries].size} episodes=#{result[:episodes].size}" }
              result
            end

            # This additive interface retains all supported caller keywords.
            def feedback(state:, scope:, id:, outcome:, evidence_id:, replacement: nil, conversation: nil, # rubocop:disable Metrics/ParameterLists
                         schema: nil, basis: nil, occurred_at: nil, speaker: nil, **context)
              draft = working_copy(state, scope, schema: schema)
              row = draft[:entries].find { |entry| entry[:id] == id }
              action = Legion::Extensions::Agentic::Memory::PartnerKnowledge::Reducer::FEEDBACK[outcome.to_s]
              log.debug { "[memory] operation=partner_feedback matched=#{!row.nil?} action=#{action || :unknown}" }
              return draft unless row && action

              if action == 'correct'
                return draft unless valid_value?(value: replacement)
                # A text-only correction cannot amend the conditions of unchanged work.
                return draft if %w[need opportunity].include?(row[:kind]) && replacement == row[:value]
              end

              concept = row.slice(:kind, :scope, :topic).merge(
                ref: id, action: action, value: replacement, source: 'explicit', confidence: 1.0
              )
              conversation ||= digest([scope, 'review'])
              held_ids = context.fetch(:held_ids, [])
              held_ids -= [id] if action == 'forget'
              copy(reduce(draft, { concepts: [concept] }, evidence_id, conversation,
                          held_ids: held_ids, basis: basis, occurred_at: occurred_at, speaker: speaker))
            end

            def forget(state:, scope:, id:, **)
              draft = working_copy(state, scope)
              row = draft[:entries].find { |entry| entry[:id] == id }
              retire(draft, row, veto: false) if row
              log.debug { "[memory] operation=partner_forget matched=#{!row.nil?} retained=#{draft[:entries].size}" }
              draft
            end

            def review(state:, scope:, **)
              policy = Legion::Extensions::Agentic::Memory.settings[:partner_knowledge]
              Legion::Extensions::Agentic::Memory::Validation.partner_knowledge!(partner_knowledge: policy)
              result = copy(review_entries(valid_snapshot?(state, scope) ? state : nil, policy: policy))
              log.debug do
                "[memory] operation=partner_review facts=#{result[:facts].size} hypotheses=#{result[:hypotheses].size} episodes=#{result[:episodes].size}"
              end
              result
            end

            def recall(state:, turn:, conversation:, scope:, limit: Legion::Extensions::Agentic::Memory.settings[:partner_knowledge][:recall_limit], **)
              return [] unless valid_snapshot?(state, scope)

              policy = Legion::Extensions::Agentic::Memory.settings[:partner_knowledge]

              Legion::Extensions::Agentic::Memory::Validation.partner_knowledge!(partner_knowledge: policy)
              result = copy(select_entries(state, turn, conversation, limit, mode: :facts, policy: policy))
              log.debug { "[memory] operation=partner_recall facts=#{result.size}" }
              result
            end

            def hypotheses(state:, turn:, conversation:, scope:, limit: Legion::Extensions::Agentic::Memory.settings[:partner_knowledge][:hypothesis_limit], **)
              return [] unless valid_snapshot?(state, scope)

              policy = Legion::Extensions::Agentic::Memory.settings[:partner_knowledge]

              Legion::Extensions::Agentic::Memory::Validation.partner_knowledge!(partner_knowledge: policy)
              result = copy(select_entries(state, turn, conversation, limit, mode: :hypotheses, policy: policy))
              log.debug { "[memory] operation=partner_hypotheses returned=#{result.size}" }
              result
            end

            # The interpreter can resolve a follow-up against a hypothesis.
            # Only recall and review[:facts] are eligible for later decisions.
            def recent(state:, scope:, conversation:, limit: Legion::Extensions::Agentic::Memory.settings[:partner_knowledge][:recent_limit], turn: {}, **)
              return [] unless valid_snapshot?(state, scope)

              policy = Legion::Extensions::Agentic::Memory.settings[:partner_knowledge]

              Legion::Extensions::Agentic::Memory::Validation.partner_knowledge!(partner_knowledge: policy)
              prior = select_entries(state, turn, conversation, limit, mode: :prior, policy: policy)
              log.debug { "[memory] operation=partner_recent returned=#{prior.size}" }
              copy(prior.map do |row|
                describe_entry(row, policy: policy, schema: state[:schema]).slice(:id, :kind, :scope, :topic, :value, :source, :evidence)
              end)
            end
          end
        end
      end
    end
  end
end
