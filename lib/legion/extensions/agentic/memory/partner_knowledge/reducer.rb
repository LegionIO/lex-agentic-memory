# frozen_string_literal: true

module Legion
  module Extensions
    module Agentic
      module Memory
        class PartnerKnowledge
          module Reducer
            FEEDBACK = { 'corrected' => 'correct', 'confirmed' => 'confirm', 'rejected' => 'reject', 'forgotten' => 'forget',
                         'resolved' => 'resolved' }.freeze

            private

            def working_copy(state, scope, schema: nil)
              unless valid_snapshot?(state, scope)
                raise Legion::Extensions::Agentic::Memory::PartnerKnowledge::InvalidState, 'invalid partner knowledge scope or state'
              end

              schema = state ? state[:schema] : Legion::Extensions::Agentic::Memory::PartnerKnowledge::SCHEMA if schema.nil?
              unless schema.is_a?(Integer) && Legion::Extensions::Agentic::Memory::PartnerKnowledge::SUPPORTED_SCHEMAS.include?(schema) &&
                     !(state && state[:schema] == 2 && schema == 1)
                raise Legion::Extensions::Agentic::Memory::PartnerKnowledge::InvalidState, 'unsupported partner evidence schema'
              end

              if state
                draft = copy(state)
                if draft[:schema] == 1 && schema == 2
                  draft[:entries].each do |row|
                    row[:evidence].each { |item| item.merge!(basis: [], occurred_at: nil, speaker: nil) }
                  end
                  draft[:schema] = 2
                end
                return draft
              end

              { schema: schema, scope: scope.dup,
                entries: [], episodes: [], seen: [], vetoes: [] }
            end

            def usable_turn?(turn)
              return false unless turn.is_a?(Hash)
              return false unless %w[human user].include?(turn.fetch(:role, 'user').to_s)
              return false unless turn.fetch(:source_type, 'human_direct').to_s == 'human_direct'

              turn.values_at(:quoted, :forwarded, :document, :incognito, :replay, :replayed, :tool_call_id, :tool_result,
                             :attachment, :attachments, :sensitive, :internal, :generated, :system_generated).none?
            end

            def replay?(state, token)
              state[:seen].include?(token) || state[:entries].any? do |row|
                row[:first] == token || row[:last] == token || row[:evidence].any? { |item| item[:id] == token }
              end
            end

            def reduce(state, turn, token, conversation, held_ids:, basis: nil, occurred_at: nil, speaker: nil, &)
              provenance = source_provenance!(schema: state[:schema], basis: basis, occurred_at: occurred_at, speaker: speaker)
              return state unless usable_turn?(turn) && digest?(token) && digest?(conversation)
              return state if replay?(state, token)

              concepts = turn.fetch(:concepts, [])
              return state unless concepts.is_a?(Array) && concepts.size <= Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS

              policy = Legion::Extensions::Agentic::Memory.settings[:partner_knowledge]

              Legion::Extensions::Agentic::Memory::Validation.partner_knowledge!(partner_knowledge: policy)
              held = state[:entries].select { |row| held_ids.include?(row[:id]) }
              applied = concepts.filter_map do |concept|
                next if copied_label?(concept, turn[:content])

                apply_concept(state: state, input: concept, token: token, conversation: conversation, policy: policy, held: held,
                              basis: provenance[:basis], occurred_at: occurred_at, speaker: speaker, &)
              end
              mentioned = mentioned_ids(turn) - held_ids
              current = state[:entries].map { |row| row[:id] }
              references = ((applied + mentioned) & current).first(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CONCEPTS)
              return state if applied.empty? && references.empty?

              state[:seen] = (state[:seen] << token).last(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_SEEN)
              if references.any?
                episode = { id: token, conversation: conversation, fact_ids: references }
                state[:episodes] << episode
              end
              trim(state, policy:, held:)
              state
            end

            def source_provenance!(schema:, basis:, occurred_at:, speaker:)
              provenance = { basis: basis.nil? ? [] : basis, occurred_at: occurred_at, speaker: speaker }
              raise Legion::Extensions::Agentic::Memory::PartnerKnowledge::InvalidState, 'invalid source lineage' if schema == 2 && !provenance?(provenance)

              provenance
            end

            def copied_label?(concept, text)
              return false unless concept.is_a?(Hash) && text.is_a?(String) && text.bytesize.between?(1, 8192)
              return true unless text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?)

              terms = canonical(text).scan(/[\p{L}\p{M}\p{N}]+/)
              labels = concept.values_at(:topic, :value)
              labels << concept[:review_requirement][:claim] if concept[:review_requirement].is_a?(Hash)
              work = concept[:deliverable_requirement]
              if work.is_a?(Hash) && work[:criteria].is_a?(Array)
                labels.concat(work[:criteria].first(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CRITERIA))
              end
              labels.concat(concept[:cues].first(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CUES)) if concept[:cues].is_a?(Array)
              labels.any? do |item|
                label?(item, Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_VALUE_BYTES) &&
                  canonical(item).scan(/[\p{L}\p{M}\p{N}]+/) == terms
              end
            end

            def normalize_concept(input, policy:)
              return unless input.is_a?(Hash)

              concept = input.slice(:kind, :action, :scope, :topic, :value, :cues, :ref, :source, :confidence)
              %i[kind action scope source].each { |field| concept[field] = concept[field].to_s }
              return unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::KINDS.include?(concept[:kind])
              return unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::SCOPES.include?(concept[:scope])
              return unless Legion::Extensions::Agentic::Memory::PartnerKnowledge::SOURCES.include?(concept[:source]) && confidence?(concept[:confidence])

              concept[:ref] = nil if concept[:ref] == ''
              return if concept[:ref] && !digest?(concept[:ref])
              return if copied_label?(concept, input[:evidence])

              concept.merge!(requirements_for(input))
              return unless admissible_requirements?(concept: concept, policy: policy)

              concept[:approach] = input[:approach] if reviewed_approach?(concept, input[:approach])
              concept
            end

            def admissible_requirements?(concept:, policy:)
              return true if requirements_for(concept).empty?
              return false if concept.key?(:deliverable_requirement) && concept[:action] == 'correct' && !concept[:ref]
              return false if concept[:confidence] < policy[:direct_threshold]

              direct_change?(concept) && work_requirements?(concept)
            end

            # The Language reviewer supplies this optional category independently
            # of the original wording. Never infer it from the label or cues.
            def reviewed_approach?(concept, approach)
              concept[:kind] == 'preference' && direct_change?(concept) &&
                Legion::Extensions::Agentic::Memory::PartnerKnowledge::APPROACHES.include?(approach)
            end

            def direct_change?(concept) = direct?(concept) && %w[assert correct].include?(concept[:action])

            # Carry trusted source fields separately from interpreted concepts.
            def apply_concept(state:, input:, token:, conversation:, policy:, held:, basis:, occurred_at:, speaker:, **, &) # rubocop:disable Metrics/ParameterLists
              concept = normalize_concept(input, policy: policy)
              return unless concept
              return if protected_claim?(state, concept, held)

              evidence = { id: token, conversation: conversation, source: concept[:source], confidence: concept[:confidence].to_f }
              evidence.merge!(basis: copy(basis), occurred_at: copy(occurred_at), speaker: copy(speaker)) if state[:schema] == 2
              if concept[:action] == 'assert'
                return if held.size >= policy[:max_entries]
                return unless valid_claim?(concept)
                return if concept[:ref] && !same_claim?(target(state, concept), concept)

                return assert_claim(state: state, claim: concept, evidence: evidence, policy: policy)
              end
              return unless direct?(concept)

              row = target(state, concept)
              revise(state: state, concept: concept, row: row, evidence: evidence, policy: policy, &) if row
            end

            # A held claim is omitted from the interpreter's prior list.
            # A new assertion can therefore name its topic without its ID.
            def protected_claim?(state, concept, held)
              return false if held.empty?

              row = concept[:ref] ? target(state, concept) : concept
              return false unless row && label?(row[:topic], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES)
              return held.include?(row) if concept[:action] == 'forget' && concept[:ref]

              held.any? { |entry| held_subject(entry) == held_subject(row) }
            end

            # A repeated obstacle may be interpreted as either a need or
            # an opportunity. Neither label releases a pending withdrawal.
            def held_subject(row)
              kind, scope, topic = topic_key(row)
              [%w[need opportunity].include?(kind) ? 'work' : kind, scope, topic]
            end

            def valid_claim?(concept)
              label?(concept[:topic], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES) &&
                label?(concept[:value], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_VALUE_BYTES) &&
                cues?(concept.fetch(:cues, []))
            end

            def same_claim?(row, concept)
              row && topic_key(row) == topic_key(concept) && canonical(row[:value]) == canonical(concept[:value])
            end

            # A stale reference may never fall back to a similar topic or to
            # whichever fact happens to be most recent.
            def target(state, concept)
              if concept[:ref]
                return state[:entries].find do |row|
                  row[:id] == concept[:ref] && row[:scope] == concept[:scope] && row[:kind] == concept[:kind]
                end
              end
              return unless label?(concept[:topic], Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_TOPIC_BYTES)

              matches = state[:entries].select { |row| topic_key(row) == topic_key(concept) }
              return unless matches.one?
              # A topic alone cannot identify a correction to a passage request.
              return if concept[:action] == 'correct' && matches.first.dig(:evidence_requirement, :display)

              matches.first
            end

            def revise(state:, concept:, row:, evidence:, policy:, **)
              case concept[:action]
              when 'forget', 'reject', 'resolved'
                return if concept[:action] == 'resolved' && !%w[need opportunity].include?(row[:kind])

                retire(state, row, veto: concept[:action] != 'forget')
                row[:id]
              when 'confirm'
                discard_alternatives(state, row)
                support(state: state, row: row, evidence: evidence, cues: [], policy: policy)
              when 'correct'
                requirements = requirements_for(concept)
                replacement = row.slice(:topic, :scope, :kind).merge(concept.slice(:value, :cues, :approach), requirements)
                return unless valid_claim?(replacement)

                # A correction to one requirement keeps the others on the same
                # work. A replacement of the work itself needs fresh evidence.
                amendment = requirements.any? && same_claim?(row, replacement)
                if amendment
                  retained = requirements_for(row)
                  replacement = retained.merge(replacement)
                  return unless work_requirements?(replacement)

                  if row[:value] == replacement[:value] && requirements_for(replacement) == retained
                    yield row[:id], policy if block_given? && concept[:ref] == row[:id]
                    return
                  end
                end

                # Amending a requirement does not settle other claims on this
                # topic. Confirmation and a replacement of the claim still do.
                discard_alternatives(state, row) unless amendment
                retire(state, row, veto: false)
                assert_claim(state: state, claim: replacement, evidence: evidence, policy: policy)
              end
            end

            def discard_alternatives(state, row)
              state[:entries].dup.each do |other|
                next if other == row || topic_key(row) != topic_key(other)

                retire(state, other, veto: false)
              end
            end

            def assert_claim(state:, claim:, evidence:, policy:, **)
              fingerprint = veto_id(state, claim)
              siblings = state[:entries].select { |row| topic_key(row) == topic_key(claim) }
              row = siblings.find { |item| same_claim?(item, claim) }
              revised = selection_change(row: row, claim: claim) if row
              return if revised == :incompatible

              if direct?(evidence)
                state[:vetoes].delete(fingerprint)
                siblings.each { |other| retire(state, other, veto: false) unless other == row || explicit?(other) }
              elsif state[:vetoes].include?(fingerprint) || (!row && siblings.any? { |other| explicit?(other) })
                return
              end

              if revised
                retire(state, row, veto: false)
                claim = revised
                row = nil
              end
              row ||= new_entry(state, claim, evidence[:id])
              support(state: state, row: row, evidence: evidence, cues: claim.fetch(:cues, []), policy: policy)
            end

            def selection_change(row:, claim:)
              return claim if claim.key?(:approach) && row[:approach] != claim[:approach]

              updates = requirements_for(claim)
              return if updates.empty?

              retained = requirements_for(row)
              return :incompatible if different_product?(current: retained, incoming: updates)

              if retained[:evidence_requirement] && updates[:evidence_requirement]
                source = asserted_source(current: retained[:evidence_requirement], incoming: updates[:evidence_requirement])
                return :incompatible unless source

                updates[:evidence_requirement] = source
              end
              current = retained[:deliverable_requirement]
              incoming = updates[:deliverable_requirement]
              if current && incoming && current[:format] == incoming[:format] && (incoming[:criteria] - current[:criteria]).empty?
                updates.delete(:deliverable_requirement)
              end

              combined = retained.merge(updates)
              return if combined == retained
              return :incompatible unless work_requirements?(row.merge(combined))

              claim.merge(combined)
            end

            # Two independent products can share a short work summary. When
            # both the documents and the product change, require a correction.
            def different_product?(current:, incoming:, **)
              before = current[:deliverable_requirement]
              after = incoming[:deliverable_requirement]
              return false unless before && after
              return false unless disjoint_labels?(current.dig(:evidence_requirement, :references), incoming.dig(:evidence_requirement, :references))

              before[:format] != after[:format] || disjoint_labels?(before[:criteria], after[:criteria])
            end

            def disjoint_labels?(before, after)
              return false unless before&.any? && after&.any?

              earlier = before.map { |label| canonical(label) }
              after.none? { |label| earlier.include?(canonical(label)) }
            end

            # Language can rebuild the source phrase from just the labels in
            # this turn. Compare their identities before accepting a new phrase.
            def asserted_source(current:, incoming:, **)
              required = current[:references].map { |label| canonical(label) }
              supplied = incoming[:references].map { |label| canonical(label) }
              shared = supplied & required
              if shared.any? && shared.size < required.size
                return if incoming.key?(:display) || shared.size != supplied.size || incoming[:scope] != current[:scope]

                return current
              end

              return incoming unless shared.size == supplied.size && current[:scope] == incoming[:scope]
              return incoming unless same_source_phrase?(current: current, incoming: incoming)
              return current unless incoming.key?(:display)
              return unless supplied.size == required.size

              current.merge(display: incoming[:display])
            end

            # Reordering a complete citation list also reorders its literal
            # source phrase. Keep all other wording significant.
            def same_source_phrase?(current:, incoming:, **)
              original = canonical(current[:source])
              repeated = canonical(incoming[:source])
              return true if original == repeated
              return false unless current[:references].size == incoming[:references].size

              current[:references].zip(incoming[:references]).each do |before, after|
                prefix, first, original = original.partition(canonical(before))
                other, second, repeated = repeated.partition(canonical(after))
                return false if first.empty? || second.empty? || prefix != other
              end
              original == repeated
            end

            def new_entry(state, claim, token)
              row = claim.slice(:kind, :scope, :topic, :value, :approach).merge(requirements_for(claim))
                         .merge(first: token, last: token, evidence: [], cues: [])
              row[:id] = fact_id(row, state[:scope])
              row
            end

            # Repetition inside one conversation can clarify a claim but cannot
            # give it a second independent vote.
            def support(state:, row:, evidence:, cues:, policy:, **)
              if state[:schema] == 2 && retain_source!(row: row, evidence: evidence, policy: policy)
                row[:last] = evidence[:id]
                return row[:id]
              end
              existing = row[:evidence].find { |item| item[:conversation] == evidence[:conversation] }
              strongest = [existing, evidence].compact.max_by { |item| evidence_rank(evidence: item, policy: policy, schema: state[:schema]) }
              merge_lineage!(strongest: strongest, existing: existing, evidence: evidence) if state[:schema] == 2 && existing
              if strongest.equal?(evidence)
                row[:evidence].delete(existing)
                row[:evidence] << evidence
              end
              row[:last] = evidence[:id]
              row[:cues] = (row[:cues] + cues).uniq { |text| canonical(text) }.last(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_CUES)
              state[:entries].delete(row)
              state[:entries] << row
              row[:id]
            end

            def retain_source!(row:, evidence:, policy:)
              roots = evidence[:basis].map { |tuple| tuple.first(2) }
              original = row[:evidence].find { |item| item[:basis].map { |tuple| tuple.first(2) }.intersect?(roots) }
              if original
                evidence.merge!(copy(original.slice(:occurred_at, :speaker)))
                retained = row[:evidence].flat_map { |item| item[:basis] }
                evidence[:basis] = evidence[:basis].map do |tuple|
                  copy(retained.find { |prior| prior.first(2) == tuple.first(2) } || tuple)
                end
              end
              repeated = row[:evidence].find { |item| roots.any? && (roots - item[:basis].map { |tuple| tuple.first(2) }).empty? }
              return false unless repeated

              stronger = (evidence_rank(evidence: evidence, policy: policy, schema: 2) <=> evidence_rank(evidence: repeated, policy: policy, schema: 2)) == 1
              repeated.merge!(evidence.slice(:source, :confidence)) if stronger
              true
            end

            def merge_lineage!(strongest:, existing:, evidence:)
              roots = (existing[:basis] + evidence[:basis]).uniq { |tuple| tuple.first(2) }
              if roots.size > Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_EVIDENCE
                raise Legion::Extensions::Agentic::Memory::PartnerKnowledge::InvalidState, 'conversation lineage exceeds evidence bound'
              end

              strongest[:basis] = copy(roots)
            end

            # Direct evidence retains its precedence for corrections. A tentative
            # assertion cannot displace an independent vote that qualifies now.
            def evidence_rank(evidence:, policy:, schema:, **)
              return [0, evidence[:confidence]] if schema == 2 && evidence[:basis].empty?

              return [2, evidence[:confidence]] if direct?(evidence)
              return [1, evidence[:confidence]] if qualifying_inference?(evidence: evidence, policy: policy, schema: schema)

              [0, evidence[:confidence]]
            end

            def qualifying_inference?(evidence:, policy:, schema:, **)
              (schema == 1 || evidence[:basis].any?) && evidence[:source] == 'inferred' && evidence[:confidence] >= policy[:support_threshold]
            end

            def independent_evidence(row:, policy:, schema:)
              return row[:evidence] if schema == 1

              components = []
              row[:evidence].each do |item|
                roots = item[:basis].map { |tuple| tuple.first(2) }
                next if roots.empty?

                joined, separate = components.partition do |group|
                  group.any? do |prior|
                    prior[:conversation] == item[:conversation] || prior[:basis].map { |tuple| tuple.first(2) }.intersect?(roots)
                  end
                end
                components = separate + [joined.flatten(1) + [item]]
              end
              components.map do |group|
                row[:evidence].select { |item| group.include?(item) }.max_by do |item|
                  evidence_rank(evidence: item, policy: policy, schema: schema)
                end
              end
            end

            def veto_id(state, row)
              digest([state[:scope], *topic_key(row), canonical(row[:value])])
            end

            def retire(state, row, veto:)
              state[:entries].delete(row)
              state[:episodes].each { |episode| episode[:fact_ids].delete(row[:id]) }
              state[:episodes].reject! { |episode| episode[:fact_ids].empty? }
              return unless veto

              state[:vetoes] = (state[:vetoes] | [veto_id(state, row)]).last(Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_ENTRIES)
            end

            def trim(state, policy:, held:)
              # Apply a smaller retention budget on the next accepted update.
              # Keep the full replay and veto ledgers even when inferences expire.
              state[:episodes] = state[:episodes].last(policy[:max_episodes])
              window = state[:seen].last(policy[:inference_window])
              (state[:entries] - held).each do |row|
                [row[:evidence].size - policy[:max_evidence], 0].max.times do
                  row[:evidence].delete(row[:evidence].min_by { |item| evidence_rank(evidence: item, policy: policy, schema: state[:schema]) })
                end
                retire(state, row, veto: false) unless explicit?(row) || window.include?(row[:last])
              end
              [state[:entries].size - policy[:max_entries], 0].max.times do
                candidates = state[:entries] - held
                victim = candidates.find { |row| !explicit?(row) } || candidates.first
                break unless victim

                retire(state, victim, veto: false)
              end
            end
          end
        end
      end
    end
  end
end
