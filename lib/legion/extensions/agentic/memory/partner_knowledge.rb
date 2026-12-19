# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge/schema'
require 'legion/extensions/agentic/memory/partner_knowledge/reducer'
require 'legion/extensions/agentic/memory/partner_knowledge/selection'

module Legion
  module Extensions
    module Agentic
      module Memory
        # The caller owns the transaction, authentication and durable replay
        # index. This reducer only processes bounded structured observations.
        class PartnerKnowledge
          class InvalidState < IOError; end

          class << self
            include Legion::Extensions::Agentic::Memory::PartnerKnowledge::Schema
            include Legion::Extensions::Agentic::Memory::PartnerKnowledge::Reducer
            include Legion::Extensions::Agentic::Memory::PartnerKnowledge::Selection

            def valid?(state:, scope:, **)
              valid_snapshot?(state, scope)
            end

            def valid_value?(value:, **)
              label?(value, MAX_VALUE_BYTES)
            end

            def observe(state:, turn:, evidence_id:, conversation:, scope:, **)
              draft = working_copy(state, scope)
              copy(reduce(draft, turn, evidence_id, conversation))
            end

            def feedback(state:, scope:, id:, outcome:, evidence_id:, replacement: nil, conversation: nil, **)
              draft = working_copy(state, scope)
              row = draft[:entries].find { |entry| entry[:id] == id }
              action = Legion::Extensions::Agentic::Memory::PartnerKnowledge::Reducer::FEEDBACK[outcome.to_s]
              return draft unless row && action
              return draft if action == 'correct' && !valid_value?(value: replacement)

              concept = row.slice(:kind, :scope, :topic).merge(
                ref: id, action: action, value: replacement, source: 'explicit', confidence: 1.0
              )
              conversation ||= digest([scope, 'review'])
              copy(reduce(draft, { concepts: [concept] }, evidence_id, conversation))
            end

            def forget(state:, scope:, id:, **)
              draft = working_copy(state, scope)
              row = draft[:entries].find { |entry| entry[:id] == id }
              retire(draft, row, veto: false) if row
              draft
            end

            def review(state:, scope:, **)
              copy(review_entries(valid_snapshot?(state, scope) ? state : nil))
            end

            def recall(state:, turn:, conversation:, scope:, limit: 3, **)
              return [] unless valid_snapshot?(state, scope)

              copy(select_entries(state, turn, conversation, limit, mode: :facts))
            end

            def hypotheses(state:, turn:, conversation:, scope:, limit: 1, **)
              return [] unless valid_snapshot?(state, scope)

              copy(select_entries(state, turn, conversation, limit, mode: :hypotheses))
            end

            # The interpreter can resolve a follow-up against a hypothesis.
            # Only recall and review[:facts] are eligible for later decisions.
            def recent(state:, scope:, conversation:, limit: 5, turn: {}, **)
              return [] unless valid_snapshot?(state, scope)

              prior = select_entries(state, turn, conversation, limit, mode: :prior)
              copy(prior.map { |row| describe_entry(row).slice(:id, :kind, :scope, :topic, :value, :source) })
            end
          end
        end
      end
    end
  end
end
