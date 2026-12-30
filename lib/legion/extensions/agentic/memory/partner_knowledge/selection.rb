# frozen_string_literal: true

module Legion
  module Extensions
    module Agentic
      module Memory
        class PartnerKnowledge
          module Selection
            REMOVALS = %w[forget reject resolved correct].freeze

            private

            def review_entries(state, policy:)
              result = { facts: [], hypotheses: [], episodes: [] }
              return result unless state

              result[:episodes] = state[:episodes].reverse
              if state[:schema] == 2
                result[:episodes] = result[:episodes].map do |episode|
                  episode.merge(evidence: state[:entries].flat_map { |row| row[:evidence] }.select { |item| item[:id] == episode[:id] })
                end
              end
              work_kinds = %w[need opportunity]
              groups = state[:entries].group_by { |row| topic_key(row) }
              state[:entries].reverse_each do |row|
                siblings = groups.fetch(topic_key(row))
                item = describe_entry(row, policy: policy, schema: state[:schema])
                support = qualifying_ids(row: row, policy: policy, schema: state[:schema])
                established = siblings.one? && established?(row: row, policy: policy, support: support, schema: state[:schema])
                if established
                  item.merge!(row.slice(:approach), requirements_for(row))
                  # Executive can require more independent support than Memory.
                  # Keep every retained ID available for a later withdrawal.
                  item[:support_ids] = support if item[:source] == 'inferred' && work_kinds.include?(item[:kind])
                  result[:facts] << item
                else
                  item[:reason] = siblings.one? ? 'needs_confirmation' : 'conflicting_values'
                  result[:hypotheses] << item
                end
              end
              result
            end

            def established?(row:, policy:, support:, schema:, **)
              # An inference must never override a direct statement, even if
              # the operator requires stronger confidence to use it as a fact.
              return support.size >= policy[:support_count] unless explicit?(row)

              independent_evidence(row: row, policy: policy, schema: schema).any? do |item|
                direct?(item) && item[:confidence] >= policy[:direct_threshold]
              end
            end

            def qualifying_ids(row:, policy:, schema:, **)
              independent_evidence(row: row, policy: policy, schema: schema).filter_map do |item|
                item[:id] if qualifying_inference?(evidence: item, policy: policy, schema: schema)
              end
            end

            def describe_entry(row, policy:, schema:)
              strongest = row[:evidence].max_by { |item| evidence_rank(evidence: item, policy: policy, schema: schema) }
              result = row.slice(:id, :kind, :scope, :topic, :value, :cues).merge(
                source: strongest[:source], confidence: strongest[:confidence],
                evidence_ids: independent_evidence(row: row, policy: policy, schema: schema).map { |item| item[:id] }
              )
              result[:evidence] = row[:evidence] if schema == 2
              result
            end

            def mentioned_ids(turn)
              ids = turn[:relevant_ids]
              return [] unless ids.is_a?(Array)

              ids.first(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS).select { |id| digest?(id) }.uniq
            end

            def select_entries(state, turn, conversation, limit, mode:, policy:)
              return [] unless state && digest?(conversation) && usable_turn?(turn) && limit.is_a?(Integer) && limit.positive?

              grouped = review_entries(state, policy: policy)
              candidates = mode == :prior ? state[:entries].reverse : grouped.fetch(mode)
              episodes = grouped[:episodes].select { |event| event[:conversation] == conversation }
              recent = episodes.flat_map { |episode| episode[:fact_ids] }.uniq
              scores = query_context(state, turn, episodes.first, recent)
              ranked = rank(candidates, state[:scope], turn, scores, mode, policy: policy)
              ranked.sort_by { |item| item.drop(1) }.first([limit, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS].min).map(&:first)
            end

            # A reviewed turn has already selected its grounded references.
            # An empty selection is meaningful. Do not infer a second set from
            # fragments in stored descriptions, cue text or the recent thread.
            def query_context(state, turn, episode, recent)
              if turn.key?(:relevant_ids) || turn.key?(:input_id)
                ids = mentioned_ids(turn) | fresh_ids(state, episode, turn[:input_id])
                return { recent: recent, mentions: ids, reviewed: true }
              end

              follow_up = turn[:follow_up] == true && episode&.dig(:fact_ids)&.one?
              topic = canonical(turn[:topic]) if label?(turn[:topic], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES)
              cues = cues?(turn[:cues]) ? turn[:cues].map { |cue| canonical(cue) }.uniq : []
              { recent: recent, mentions: follow_up ? recent.first(1) : [], topic: topic, cues: cues }
            end

            # GAIA supplies the authenticated input ID, never the interpreter.
            # An episode can also mention old facts. Only evidence attributable
            # to this exact input and conversation qualifies as a new fact.
            def fresh_ids(state, episode, token)
              return [] unless digest?(token) && episode && episode[:id] == token

              state[:entries].filter_map do |row|
                next unless row[:last] == token && episode[:fact_ids].include?(row[:id])

                policy = Legion::Extensions::Agentic::Memory.settings[:partner_knowledge]
                supported = independent_evidence(row: row, policy: policy, schema: state[:schema]).any? do |event|
                  event[:id] == token && event[:conversation] == episode[:conversation]
                end
                supported = fresh_source?(row: row, token: token) if supported && state[:schema] == 2
                row[:id] if supported
              end
            end

            def fresh_source?(row:, token:)
              event = row[:evidence].find { |item| item[:id] == token }
              roots = event[:basis].map { |tuple| tuple.first(2) }
              row[:evidence].none? do |prior|
                prior[:id] != token && prior[:basis].map { |tuple| tuple.first(2) }.intersect?(roots)
              end
            end

            def rank(candidates, scope, turn, scores, mode, policy:)
              recent = scores[:recent]
              candidates.each_with_index.filter_map do |row, index|
                next if mode != :prior && overridden?(row, turn)

                score = relevance(row, scores, mode)
                next unless score.positive?

                row = for_confirmation(row, scope, score, policy: policy) if mode == :hypotheses

                [row, -score, recent.index(row[:id]) || recent.size, index]
              end
            end

            def for_confirmation(row, scope, score, policy:)
              match = case score
                      when 900.. then 1.0
                      when 100.. then policy[:topic_relevance]
                      # Only multi-cue matches reach this branch. Recency and
                      # single cues are restricted to :prior, never a prompt.
                      else policy[:cue_relevance]
                      end
              row.merge(domain: digest([scope, *topic_key(row)]), relevance: match, evidence_count: row[:evidence_ids].size)
            end

            def overridden?(row, turn)
              return false unless turn[:concepts].is_a?(Array)

              turn[:concepts].first(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS).any? do |concept|
                next false unless concept.is_a?(Hash) && concept[:kind].to_s == row[:kind]

                removes = REMOVALS.include?(concept[:action].to_s)
                next (removes || concept[:scope].to_s == 'turn') && concept[:ref] == row[:id] if concept[:ref]
                next false unless label?(concept[:topic], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES)
                next false unless canonical(concept[:topic]) == canonical(row[:topic])

                concept[:scope].to_s == 'turn' || (removes && concept[:action].to_s != 'correct')
              end
            end

            def relevance(row, scores, mode)
              rank = scores[:mentions].index(row[:id])
              return 1000 - rank if rank
              return 0 if scores[:reviewed]
              return 100 if scores[:topic] == canonical(row[:topic])

              matches = (row[:cues].map { |cue| canonical(cue) } & scores[:cues]).size
              return matches * 10 if matches >= 2
              return 0 unless mode == :prior
              return 10 if matches == 1

              scores[:recent].include?(row[:id]) ? 1 : 0
            end
          end
        end
      end
    end
  end
end
